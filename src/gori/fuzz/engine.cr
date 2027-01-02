require "uri"
require "../repeater/engine"
require "../repeater/h2_engine"
require "../proxy/codec/http1"
require "../outbound"
require "../env"
require "../session_refresh/hook"
require "../request_macro/lane"
require "../scope"
require "../repeater/conn_pool"
require "../repeater/redirect"
require "../repeater/h2_pool"
require "../repeater/h3_pool"
require "../pacing"
require "wait_group"

module Gori::Fuzz
  # The keep-alive pool moved to `Repeater::ConnPool` when Discover became its second caller
  # (it is transport over `Repeater::Engine`, not anything fuzz-specific). The fuzz-side name
  # is what the sweep code, its spec and half a dozen comments say, so it stays spelled here.
  alias ConnPool = Repeater::ConnPool
  # The HTTP/2 half of the same idea, and the abstract both answer to. A sweep holds ONE of
  # them, chosen by the run's protocol, and every surface that reports handshakes reads the
  # abstract — see `Repeater::Pool`.
  alias H2Pool = Repeater::H2Pool
  alias Pool = Repeater::Pool

  # The origin a run targets (also the boundary for redirect following).
  #
  # The scheme is folded ws→http / wss→https at construction so the TLS decision is correct
  # by construction for EVERY surface that builds an Origin — the Fuzzer/Miner/Sequencer Plan
  # builders, Repeater Minimize (TUI/CLI/MCP), and Probe active. `Sender#send` dials through
  # `Repeater::Engine`/`H2Engine`, which decide TLS with `scheme == "https"` ALONE, so a
  # `wss://` target (from an operator TARGET field, `--target`, an MCP `url`, or a captured WS
  # flow row replayed one-shot) that reached them unfolded went out CLEARTEXT to a TLS port,
  # leaking the request's cookies and auth. Only `http`/`https` are recorded by the capture
  # proxy, so this fold is a no-op on a normal captured origin. Repeater::Plan folds the same
  # way on its own tuple path; centralising it here removes the ad hoc per-CLI guards.
  struct Origin
    getter scheme : String
    getter host : String
    getter port : Int32

    def initialize(scheme : String, @host : String, @port : Int32)
      @scheme = case scheme
                when "ws"  then "http"
                when "wss" then "https"
                else            scheme
                end
    end

    # The origin a run dials for target text `raw`. A scheme other than http(s) (after the ws
    # fold) is refused here, before any gate judges it: `ftp://host/x` would otherwise be matched
    # against scope rules written for `http://` and then sent as plaintext HTTP anyway.
    def self.dial(raw : String) : Origin
      origin = new(*Repeater::FlowRequest.dial_target(raw))
      unless origin.scheme.in?("http", "https")
        raise Repeater::FlowRequest::DialTargetError.new(
          "unsupported target scheme #{origin.scheme.inspect} (use http:// or https://)", raw, unresolved: false)
      end
      origin
    end
  end

  # The send seam. Swappable so specs (and the baseline calibrator) can drive the
  # engine without a real socket.
  abstract class Backend
    abstract def send(bytes : Bytes) : Repeater::Result
    abstract def origin : Origin

    # `verbatim`: byte ranges of `bytes` whose PROVENANCE is not the template's — today,
    # the fuzz payloads `Fuzz::Generator` spliced in (`Job#payload_spans`). A backend that
    # rewrites the request before the socket must leave them alone; one that does not
    # rewrite anything ignores the argument, which is why this is a concrete delegation
    # rather than a second abstract: every spec double and every wrapper backend in the tree
    # keeps compiling as a three-line class, and only `Sender` — the one that substitutes
    # session bindings — overrides it.
    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      send(bytes)
    end

    # The MAXIMAL `verbatim` span: "no byte of this buffer is eligible to expand."
    #
    # One spelling, because EVIDENCE and a payload exclusion are the same mechanism at
    # different widths — see `Sender#evidence?`. `Env.expand` and `Env.scan_unresolved` walk
    # `verbatim` with a cursor, so a `{0, n}` span is hit on the first iteration, copies the
    # whole buffer in one write and sets `i = n`: both halves of the gate become exact no-ops
    # rather than "a scan that happens to match nothing". `Env.clip_spans` splits it correctly
    # across the head/body boundary, so this is honest at the two-slice level too.
    def self.all_verbatim(bytes : Bytes) : Array({Int32, Int32})
      [{0, bytes.size}]
    end

    # PROVENANCE of the buffers this backend is being handed: true when they are CAPTURED
    # evidence rather than something an operator authored. Answered by the BACKEND rather
    # than re-decided at each `send` call, because the call sites are engines
    # (`Fuzz::Engine`, `Miner::Baseline`, `Sequencer::Engine`, `Repeater::Minimize`) that
    # receive a ready-made Backend and never see the plan options — while the plan builder
    # that DOES know is the one constructing the `Sender`. See `Sender#evidence?`.
    #
    # Reported here, and delegated (not defaulted) by the wrappers below, for the same
    # reason `blocked` and `extra_requests` are: a wrapper is what the engine holds, so a
    # `false` that stopped at the outermost layer would describe every wrapped run wrongly.
    def evidence? : Bool
      false
    end

    # Whether this backend speaks HTTP/2 to the origin. Read by `Engine#redirect_request`,
    # which WRITES a request of its own for every hop it follows: on h1 that hop carries
    # `Connection: close` so the keep-alive pool gives it its own socket, and on h2 that same
    # line is a connection-specific field RFC 9113 §8.2.2 tells a server to treat as MALFORMED
    # — so every hop of an h2 sweep was refused (or reset) by a conforming origin, for a
    # header the operator never wrote. Delegated by the wrappers, as `evidence?` is, because
    # the wrapper is what the engine holds.
    def http2? : Bool
      false
    end

    # The backend sends over HTTP/3. Everything `http2?` is asked for above holds here too —
    # RFC 9114 §4.2 forbids the same connection-specific fields — so a reader that means "not
    # HTTP/1.1" asks `field_framed?`.
    def http3? : Bool
      false
    end

    def field_framed? : Bool
      http2? || http3?
    end

    # Whether this backend parks connections for reuse (a keep-alive `Repeater::Pool`). Read by
    # `Engine#redirect_request` for the h1 twin of the reason it reads `http2?`: a hop is a
    # bodyless GET gori wrote itself, and `Connection: close` on it made
    # `ConnPool.reusable_request?` refuse the socket, so every hop of a pooled sweep dialed a
    # fresh one. Delegated by the wrappers, as `http2?` is.
    def pooled? : Bool
      false
    end

    # Sends this backend REFUSED before the socket — Sandbox, an explicit exclude rule, or
    # a session binding nothing has bound yet. Zero for a backend with no gate.
    #
    # Counting these was never the problem; not REPORTING them was. A refused send still
    # produces a Result with an error, so it lands in `errors` and vanishes into a number
    # that also covers timeouts and 500s — and a run where every single send was refused
    # came back as `sent:N, matched:0` with an empty result list, which reads as "the
    # payloads were tried and nothing matched". For a security tool that is the worst
    # possible failure mode: a false negative that looks like a clean bill of health.
    def blocked : Int64
      0_i64
    end

    # The first refusal, verbatim, so a surface can SAY why rather than only count.
    def blocked_reason : String?
      nil
    end

    # The `$BIND` references the requests carried as text (`Env.unresolved_bind`), each once. A
    # sweep whose session never bound measures the target as a stranger, and no row says so.
    def unresolved_bind : Array(String)
      [] of String
    end

    # Release any transport a backend is holding open (the keep-alive pool's parked
    # sockets). Called once when a run ends. A no-op by default so the spec doubles and
    # the connection-per-send backends stay three-line classes.
    def close : Nil
    end

    # Requests this backend put on the wire BELOW the caller's own count: `ConnPool`'s stale
    # re-sends (inside one `send` call) and `Sender#send_race`'s per-connection warm-ups (inside
    # one `send_race` call). `CappedBackend` counts CALLS, so without this a run that re-sent
    # three requests reported the traffic of four when seven left the machine, and a race of 50
    # with a warmup reported 50 when 100 did. `Progress#requests` documents itself as "REQUESTS
    # actually put on the wire", which is the number a tester works an agreed budget against.
    def extra_requests : Int64
      0_i64
    end

    # A wrapper's say on a pooled stale re-send (`Repeater::Pool#resend_gate`): `CappedBackend`
    # charges it to `max_requests` or refuses it at the cap. Only `Sender` holds a pool; for
    # every other backend this is a no-op, and a wrapper forwards it down.
    def resend_veto=(veto : Proc(String?, String?)) : Nil
    end

    # Send a GROUP of requests as ONE same-connection sequence, capturing each response in
    # order — the primitive the active request-smuggling / desync rule needs (see
    # `Repeater::Engine.send_pipeline`): a desync induced by member N surfaces only in the
    # response to member N+1 on the SAME socket, which fresh-connection-per-send `send` can
    # never reveal. `timeout` bounds the group's per-operation reads (nil = the backend's own).
    #
    # A CONCRETE DEFAULT, not a second abstract, and it deliberately delegates to per-member
    # `send`: every wrapper backend (`GatedBackend`/`CappedBackend`) then inherits its gating /
    # capping through the `send` overrides it already has, and every spec double stays a
    # three-line class with no group logic to write. Only `Sender` — the production transport —
    # overrides this to reach a REAL dedicated socket (the default's per-member sends are each a
    # fresh connection, so it does not prove a same-socket desync; a caller that needs the true
    # single socket is on `Sender`, and a spec that only asserts routing/gating does not need it).
    # Whole-buffer `verbatim` per member, matching how the probe path marks every send: a crafted
    # smuggling probe carries no operator `$NAME` to expand.
    def send_pipeline(requests : Array(Bytes), timeout : Time::Span? = nil) : Array(Repeater::Result)
      requests.map { |b| send(b, Backend.all_verbatim(b)) }
    end

    # Race condition: dial `jobs.size` DEDICATED connections, hold back the final byte of every
    # request until every connection is ready, then release them all in one tight write loop
    # (see `Config#race_count`). Over h2/h3 the group is one connection's single packet. `warmup`, when given, is sent and fully
    # read on each connection BEFORE its held-back request is queued.
    #
    # A CONCRETE DEFAULT, not a second abstract, for the same reason `send_pipeline` is one:
    # every wrapper backend inherits its gating/capping through the `send` override it already
    # has, and every spec double stays a three-line class. Only `Sender` overrides this to
    # reach REAL dedicated sockets and a genuine synchronized release — the default's
    # per-member `send` calls are each a fresh, independent connection and prove nothing about
    # timing, which is the entire point of this primitive.
    def send_race(jobs : Array(Job), warmup : Bytes? = nil, timeout : Time::Span? = nil) : Array(Repeater::Result)
      jobs.map { |j| send(j.bytes, j.payload_spans) }
    end

    # One WebSocket variation: dial, do the RFC 6455 handshake, send the payload-spliced frame
    # script, drain the origin's answer, close. Returns the SYNTHESIZED `Repeater::Result` the
    # matcher reads (head = the handshake head, body = the concatenated inbound payloads) plus
    # the facts that struct has no field for — see `WsOutcome`.
    #
    # A CONCRETE DEFAULT that ERRORS, and both halves of that are deliberate:
    #
    # * concrete, for the reason `send_pipeline` and `send_race` are — every wrapper backend and
    #   every spec double stays a three-line class with no WS logic to write.
    # * an ERROR rather than a fallback to `send(handshake)`. Sending the upgrade as a plain
    #   HTTP request would put a real request on the wire, read the 101 as a response, and
    #   return a plausible-looking row that proves nothing about the frames the run was about —
    #   the same silent-degradation trap `CappedBackend#send_race`'s comment records. A caller
    #   that genuinely wants the handshake swept as HTTP asks for it by name (`--ws-http-only`),
    #   which produces an ordinary HTTP job and never reaches here.
    #
    # `verbatim` is the HANDSHAKE's payload spans; each frame carries its own
    # (`WsFrame#payload_spans`), because they are separate buffers.
    def send_ws(handshake : Bytes, frames : Array(WsFrame),
                verbatim : Array({Int32, Int32})?) : {Repeater::Result, WsOutcome}
      {Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64,
        "this backend cannot send a WebSocket session"), WsOutcome.failed}
    end

    # WebSocket sessions that came back with a non-fatal ADVISORY, and the first one's sentence.
    # Zero for every HTTP run and for a clean WS one. Reported here rather than folded into
    # `Result#error` for the reason `Progress#ws_notes` gives: the session ran and its response
    # is real evidence, so an unconfirmed delivery must not flip a clean run's exit code — and
    # must not vanish either.
    def ws_notes : Int64
      0_i64
    end

    def ws_note_reason : String?
      nil
    end
  end

  # Production backend over the Repeater engines (fresh connection per send — there is
  # no upstream pool; worker count == max simultaneous connections).
  #
  # The `Gori::Outbound` decision is a REQUIRED constructor argument, not a wrapper the
  # caller may forget: this is the one sender every automated sweep on every surface
  # (Fuzzer, Miner, Sequencer, Repeater minimize, Probe active — TUI, `gori run`, MCP)
  # dials through, so requiring it here is what makes "no active request leaves gori
  # without a scope decision" a compile-time property instead of a convention. It
  # replaces the old opt-in `ScopedBackend` wrapper, whose absence was invisible.
  class Sender < Backend
    getter origin : Origin
    # Sends refused by the scope gate — never put on the wire.
    getter blocked : Int64 = 0_i64
    getter blocked_reason : String? = nil
    getter unresolved_bind : Array(String) = [] of String
    # Race warm-up requests actually put on the wire (one per successfully-dialed connection
    # when `send_race` is given a warmup). Reported via `extra_requests`, exactly like the
    # ConnPool's stale re-sends: a per-connection send that rides BELOW the caller's own count,
    # so `Progress#requests` ("REQUESTS actually put on the wire") stays honest — a race of 50
    # with a warmup is 100 requests, not 50. See `Backend#extra_requests`.
    @race_warmups : Int64 = 0_i64
    # The run's keep-alive pool, or nil for connection-per-send (`keep_alive` off, or a
    # WebSocket run, which has no request/response connection to park). `ConnPool` on
    # HTTP/1.1, `H2Pool` on h2 — a surface reads the shared counters off `Repeater::Pool` and
    # never asks which. Exposed so it can report how many handshakes a run actually paid for.
    getter pool : Pool?

    # PROVENANCE, carried from the plan builder's `PlanOptions#evidence?` — the twin of
    # `Repeater::Sender#evidence?`, which has gated this same pair of passes since #501.
    #
    # Every plan builder already skips its DRAFT-time passes for a captured request
    # (`fuzz/plan.cr`, `miner/plan.cr`, `sequencer/plan.cr` all branch on `evidence?`; the
    # three minimize surfaces branch the same way inside their `resolve` proc). The decision
    # then stopped at the plan and the SEND seam ran unconditionally — so the intent was
    # preserved for env vars and silently reversed for session bindings, one seam later.
    #
    # It matters because captured traffic is full of `$NAME`-shaped bytes nobody typed. The
    # grammar is `$` + `[A-Za-z_]` + `[A-Za-z0-9_]*` with no delimiter requirement and it
    # runs over the BODY too, so Mongo's `$ne`/`$gt`/`$where`, JSON Schema's `$ref`/`$schema`
    # and a GraphQL operation — which is MADE of `$variable` references — are all tokens
    # here. With an ordinary extract rule named `id` bound, a captured
    #
    #   {"query":"query GetUser($id: ID!) { user(id: $id) { name } }", ...}
    #
    # left for the target as `query GetUser(<live session token>: ID!)`: a real credential in
    # the target's access log, inside a request nobody authored, and no longer valid GraphQL,
    # so the sweep's verdict was about a parse error. Measured on one capture: 12 copies of
    # the token across 6 `minimize_repeater {verbatim: true}` probes, 6 across 8 `gori run
    # mine` requests, 5 across 6 `gori run sequence` requests.
    #
    # EVIDENCE IS JUST THE MAXIMAL SPAN, which is why this composes with `verbatim` rather
    # than competing with it: `send` widens the caller's spans to `Backend.all_verbatim`, a
    # strict superset of the fuzz payload spans and of the miner's injected-candidate spans,
    # so every narrower exclusion those already won still holds.
    #
    # The cost is the same one `Repeater::Sender#evidence?` names: an operator's own `$TOKEN`
    # merged INTO a capture (a TUI edit over a seeded tab) now ships literally rather than
    # resolving. That is the direction that can only be read wrong, never sent wrong.
    #
    # A ctor keyword rather than a required argument, deliberately — unlike `Gori::Outbound`,
    # which is required because there was no existing answer and a caller could silently omit
    # a scope decision. Here every caller that matters already HOLDS the boolean and is only
    # forwarding it; a required arg would buy nothing but churn across the spec doubles and
    # the probe/analyzer paths, whose buffers are handled at their own call sites.
    getter? evidence : Bool

    # The names of an evidence request that are the CAPTURE's, for a surface that can tell them
    # from the ones its operator typed since: `Repeater::Sender#evidence_literals`, same
    # meaning. Every other name resolves. nil: the whole buffer is evidence.
    getter evidence_literals : Set(String)?

    # LITERALNESS, carried from `PlanOptions#verbatim?` — the twin of
    # `Repeater::Sender#expand_bindings?`, and a separate word from `evidence?` for that one's
    # reason: a `--verbatim` template is the operator's own draft, not a capture. Off, no byte
    # of an outbound request or frame resolves a session binding (the caller's spans widen to
    # `Backend.all_verbatim`, as for evidence) and the `chrome` preset's client hints are not
    # added: `--verbatim` / `verbatim:true` promise the bytes the operator wrote, exactly. The
    # session-slot overlay still applies, as on the Repeater (`Repeater::Sender#wire`).
    getter? expand_bindings : Bool

    # Over h2/h3, send field names in the case (and with the whitespace) they were written:
    # `Repeater::Sender`'s knob of the same name, set by the same `--verbatim`. Not implied by
    # `evidence?`: a captured h1 head is title-cased, and h2 requires lowercase.
    getter? preserve_field_case : Bool

    # No byte of what this sender is handed may resolve a binding: evidence, or verbatim.
    # One race request as it goes out: bindings outside the payload spans (none on a literal
    # run), the slot overlay, and client hints unless verbatim.
    private def race_wire(job : Job) : Bytes
      verbatim = literal? ? Backend.all_verbatim(job.bytes) : job.payload_spans
      gen = generation
      lower = @preserve_field_case && framed?
      wired = Gori::Env.overlay_slot(expand_send(job.bytes, verbatim, gen),
        generation: gen, lower_names: lower)
      @expand_bindings ? Gori::Env.client_hints(wired, gen) : wired
    end

    # One pipeline member as it goes out. Bindings and `$GEN` resolve per member unless the run
    # is evidence or verbatim (pinned: spec/env_generators_spec.cr "gates the pipeline on the
    # bytes it will write").
    private def pipeline_member(b : Bytes, gen : Gori::Env::Generation) : Bytes
      wired = literal? ? b : expand_send(b, nil, gen)
      wired = Gori::Env.overlay_slot(wired, gen)
      @expand_bindings ? Gori::Env.client_hints(wired, gen) : wired
    end

    private def literal? : Bool
      !@expand_bindings || (@evidence && @evidence_literals.nil?)
    end

    # The `$BIND` references `bytes` will carry as text, read before `expand_send` takes the `$$`
    # escapes out. Never a payload's, a capture's own, or a literal run's.
    private def unset_bind(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Array(String)
      return [] of String if literal?
      Gori::Env.unresolved_bind(bytes, @evidence_literals, verbatim)
    end

    # Keep them for the run's report, unless `result` never reached the origin.
    private def note_unset(unset : Array(String), result : Repeater::Result) : Nil
      return if unset.empty? || Repeater::SendError.kind(result.error) == "connect"
      unset.each { |name| @unresolved_bind << name unless @unresolved_bind.includes?(name) }
    end

    # The `$NAME` pass over one message, `Repeater::Sender#expand_send`'s rule: a capture's own
    # names and its own `$$` stay as the origin sent them.
    private def expand_send(bytes : Bytes, verbatim : Array({Int32, Int32})?, gen : Gori::Env::Generation) : Bytes
      if literal = @evidence_literals
        Gori::Env.expand_bindings(bytes, verbatim, generation: gen, literal: literal, unescape: Gori::Env::Owns::None)
      else
        Gori::Env.expand_bindings(bytes, verbatim, generation: gen)
      end
    end

    # `keep_alive` reuses one connection across many sends (see ConnPool). `idle_conns` bounds
    # the parked sockets and should be the run's concurrency: one per worker fiber is the most
    # that can ever be checked out at once, so a larger pool would only hold dead sockets open.
    #
    # This comment used to say the "one-shot senders (Repeater minimize, Probe active) have
    # nothing to amortise", and every caller believed it. None of them is one-shot: a minimize
    # is a greedy bisection firing up to `Minimize::SEND_CAP` candidates at one origin, Probe
    # Active drives every rule's probes through ONE sender, and the Sequencer re-sends the same
    # captured request `--count` times (default 500) at a default concurrency of 1. All three
    # now opt in. The rule is not "one-shot vs sweep" — it is simply whether more than one
    # request goes to the same origin, and a caller that closes the backend when it is done.
    #
    # Whoever turns it on OWNS calling `close`, or the parked sockets outlive the run.
    # Whether the ACTIVE SESSION SLOT's header overlay applies to what this sender puts on
    # the wire. True everywhere but one caller, and the exception is the point: `Authorize`
    # supplies the identity ITSELF, one per send, and comparing them is the whole measurement.
    # With the active slot also writing its headers over the top, every identity goes out
    # wearing the same credential, every response matches the baseline by construction, and
    # the tab reports a bypass on every row — the exact false positive `Engine.live` gives up
    # keep-alive to avoid. See `Authorize::Engine.live`.
    getter? slot_overlay : Bool

    # WebSocket sessions that came back with a non-fatal advisory, and the first one's sentence.
    # See `Backend#ws_notes`.
    getter ws_notes : Int64 = 0_i64
    getter ws_note_reason : String? = nil

    # The run's TLS fingerprint override, or nil (#844). Normalised once here so the pool,
    # every send site below, and whatever a surface reports all name one spelling — see
    # `Fuzz::Config#tls_preset`, which is where the operator's choice comes from.
    getter tls_preset : String?

    # How long one send reads an event stream (#1631). SWEEP unless the caller says otherwise,
    # because every caller is a sweep (Fuzz and Miner pass their run's bound; Authorize, Probe,
    # the Sequencer and a minimize take this): one request must not wait out an open stream.
    getter sse : Repeater::StreamBound?

    # The run's TLS SNI override, or nil. BLANK IS NIL, normalised here for the same reason
    # `tls_preset` is: "" and nil both mean "no override", and the difference between them is
    # not cosmetic. `Upstream.dial_tls_result` passes `hostname: sni || host` to OpenSSL, and
    # `""` is truthy in Crystal — so an empty override sends NO SNI extension and, with
    # `verify: true` still set, performs NO hostname check on the certificate it gets back. A
    # schema-filling MCP client sends `""` for every declared property (`fuzz_start` learned
    # that in #937 and takes `.presence`; `sequence_start` and `mine_start` still hand the bare
    # string through), so the normalisation belongs at the seam all three reach rather than at
    # the one surface that remembered.
    getter sni : String?

    # A fresh mint context for one request (or frame) on this sender's dial, so a plain
    # `$GEN.USER_AGENT` agrees with the TLS preset the handshake presents (#1153).
    private def generation : Gori::Env::Generation
      Gori::Env::Generation.for_dial(@origin.host, @origin.scheme, @tls_preset)
    end

    # The active slot's before-send refresh (#1233) — see `send`. Not for a sender that
    # carries its identity itself (`slot_overlay?` false: Authorize asks per identity).
    #
    # Its login steps take the PROJECT budget's slots (`SessionRefresh#run_step` admits each)
    # but not this run's `max_requests`, nor `Progress#requests`, unlike a request macro's
    # steps (#1350), and that is deliberate: a macro is this run's own configured traffic, while
    # a refresh belongs to the SLOT. It is single-flight across every sender in the process (a
    # Fuzzer and a Sequencer crossing the expiry log in once), so charging it to whichever run
    # happened to ask first would bill one tool for another's login, and refusing it at that
    # run's cap would leave every later send on the stale credential. It records its own
    # History rows (source `refresh`), and `COOLDOWN`/`FAILURE_LIMIT` bound how often it fires.
    private def before_send_refresh : Nil
      Gori::SessionRefresh.before_send(Gori::Env.active_slot_name) if @slot_overlay
    end

    def initialize(@origin : Origin, @outbound : Gori::Outbound, @http2 : Bool, @verify : Bool,
                   sni : String? = nil, @timeout : Time::Span? = nil,
                   @overrides : Gori::HostOverrides? = nil,
                   keep_alive : Bool = false, idle_conns : Int32 = 0,
                   @evidence : Bool = false, @slot_overlay : Bool = true,
                   @expand_bindings : Bool = true,
                   @ws_idle : Time::Span = Repeater::WsEngine::DEFAULT_IDLE,
                   @ws_keep_key : Bool = false, tls_preset : String? = nil,
                   @ws_deflate : Bool = false,
                   @sse : Repeater::StreamBound? = Repeater::StreamBound::SWEEP,
                   @http3 : Bool = false, @preserve_field_case : Bool = false,
                   @evidence_literals : Set(String)? = nil)
      @sni = sni.presence
      @tls_preset = Settings.tls_preset_normalize(tls_preset)
      # h2 used to be excluded here, on the ground that "H2Engine frames its own connection
      # per send". It did, and that WAS the cost: an h2 sweep paid a TCP handshake, a TLS
      # handshake and an h2 preface round per payload, on the protocol a captured flow selects
      # automatically. `H2Pool` reuses a connection SERIALLY (stream 1, then 3, then 5) — not
      # multiplexing, which is a different program, but all of the handshake win, which is
      # what a sweep was actually paying. Same `idle_conns` reading for both: one parked
      # connection per worker fiber is the most that can ever be checked out at once.
      idle = Math.max(idle_conns, 1)
      @pool =
        if !keep_alive
          nil
        elsif @http3
          # Dialled per origin like the others; an http:// origin gets the engine's refusal on
          # its first send rather than a pool that could never connect.
          Repeater::H3Pool.new(@origin.host, @origin.port, @verify, @sni, @timeout,
            @overrides, idle, @tls_preset, @sse, @preserve_field_case) if @origin.scheme == "https"
        elsif @http2
          H2Pool.new(@origin.scheme, @origin.host, @origin.port, @verify, @sni, @timeout,
            @overrides, idle, @tls_preset, @sse, @preserve_field_case)
        else
          ConnPool.new(@origin.scheme, @origin.host, @origin.port, @verify, @sni, @timeout,
            @overrides, idle, @tls_preset, @sse)
        end
      @pool.try(&.resend_gate = -> { admit_resend })
    end

    @resend_veto : Proc(String?, String?)? = nil

    def resend_veto=(veto : Proc(String?, String?)) : Nil
      @resend_veto = veto
    end

    # The pool's stale re-send is a request like any other: the project budget's slot (#1601),
    # then the cap of whatever `CappedBackend` wraps this sender, refunding the slot when the
    # cap says no. Without it an origin that drops every other keep-alive request drew twice
    # the traffic `outbound_max_requests` was set to allow.
    #
    # The veto hears a budget refusal too (its argument), so the cap's owner latches it and the
    # run ends `budget_exhausted` — the row itself keeps the failure the first copy got.
    private def admit_resend : String?
      if err = @outbound.admit
        @resend_veto.try(&.call(err))
        return err
      end
      if err = @resend_veto.try(&.call(nil))
        @outbound.refund(1)
      end
      err
    end

    def send(bytes : Bytes) : Repeater::Result
      send(bytes, nil)
    end

    # `verbatim` excludes the run's PAYLOAD bytes from both halves below. A payload is the
    # operator's test case, not a draft: SSTI / template-injection / env-reflection payload
    # sets are made of `$X` strings, and with an extract rule up, `--payloads '$TOKEN'` went
    # out as the live session token — a real credential in an arbitrary query or body
    # position of a request aimed at the target, landing in its access log, while every
    # surface (the terminal row, `--format json`, MCP `fuzz_results`) still reported
    # `$TOKEN`.
    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      # PROVENANCE first, and by WIDENING rather than by branching: on an evidence run no
      # byte of `bytes` was authored by anyone, so the exclusion the caller asked for grows
      # to cover the whole buffer. Both halves below then read the widened list, which is the
      # invariant `Env.unbound`'s comment demands ("it has to be the SAME list"). See
      # `evidence?` for why this is the only place the two ideas need to meet: a run is
      # either template+payloads (narrow spans) or evidence (the maximal one), and the
      # maximal span contains every narrow one, so nothing a previous fix protected is lost.
      verbatim = Backend.all_verbatim(bytes) if literal?
      # Session bindings (#501) resolve HERE, per send, not at plan-build: a rotating token
      # can change between request 1 and request 20 of the same run, which is exactly the
      # run that otherwise produces a page of 401s. Env vars are untouched — the plan
      # builders already expanded those once (#356), and this pass only ever substitutes a
      # name an extract rule declares.
      #
      # A declared-but-unbound name ships LITERALLY, and there is no refusal here any more.
      # The refusal was right about the credential-shaped case (`$SESSION` with nothing bound)
      # and wrong about every other one: the token grammar is also GraphQL's variable syntax
      # and Mongo's operator syntax, so an extract rule named `id` made every captured GraphQL
      # body in the project unsendable — `Probe::Active` lost 7 of one flow's 9 checks and
      # still reported the flow scanned. See `Env.unbound`; `$$id` is the escape.
      #
      # BEFORE the scope gate, because the gate keys on the target actually sent — the same
      # rule `ClientConn` states for Match&Replace on the proxy path.
      # ONE generation across the two passes below (see `Repeater::Sender#wire`): the request's
      # own `$GEN.UUID` and one in the active slot's header overlay are the same outbound
      # request, so they resolve to the same value.
      #
      # The active slot's before-send REFRESH (#1233) first of all, so the `$NAME` pass reads the
      # value a refresh just rebound. Only when this sender wears the active slot at all: an
      # Authorize sender (`slot_overlay: false`) asks per IDENTITY instead, in `send_one`. Cheap
      # when nothing is configured — one atomic read in `SessionSlots#auto_refresh?`.
      #
      # The project budget's slot comes before all of it (#1601): a worker queued for the rate
      # must not carry a refresh or a `$GEN.TOTP` minted before its wait. A gate below that then
      # refuses hands the slot back.
      if err = @outbound.admit
        return refused(err)
      end
      before_send_refresh
      gen = generation
      unset = unset_bind(bytes, verbatim)
      bytes = expand_send(bytes, verbatim, gen)
      # The ACTIVE SESSION SLOT's header overlay, after the `$NAME` pass and BEFORE the scope
      # gate below — the gate keys on the target actually sent, and an overlay is header-only
      # so it cannot move the request line, but reading the same bytes the socket will is the
      # rule this method already follows for expansion.
      #
      # `verbatim` does NOT apply and cannot: a payload span is a range inside the message,
      # and this writes HEADER LINES. A payload spliced into a header VALUE that the active
      # slot also sets is overwritten by the slot — which is the operator's own instruction
      # ("send as this identity"), not a substitution behind their back, and is exactly what
      # selecting `as-captured` or no slot at all switches off.
      #
      # `slot_overlay?` is the one way out, for the one caller that carries its own identity
      # per send (`Authorize`). Since `verbatim` cannot express "leave the headers alone",
      # a sender that MEANS a specific identity has to be able to say so at construction.
      lower = @preserve_field_case && (@http2 || @http3)
      bytes = Gori::Env.overlay_slot(bytes, generation: gen, lower_names: lower) if @slot_overlay
      # The `chrome` preset's client hints (#1174), last, from the User-Agent these bytes now
      # carry — with or without the slot overlay, since an Authorize identity is still sent
      # over the same handshake. Not under `verbatim` (`expand_bindings?`).
      bytes = Gori::Env.client_hints(bytes, gen) if @expand_bindings
      # Sandbox mode / an explicit EXCLUDE rule hard-blocks BEFORE the socket, so a blocked
      # attempt never reaches the network, and neither budget pays for it: the project's slot
      # goes back here, the run's own in `CappedBackend#settle`.
      if err = @outbound.sweep_block(@origin.scheme, @origin.host, Gori::Outbound.request_target(bytes), @origin.port)
        @outbound.refund(1)
        return refused(err)
      end
      # The POOL first, whichever protocol it pools: it is the only branch that can reuse a
      # connection, and both unpooled engines below dial a fresh one per send.
      result =
        if p = @pool
          p.send(bytes)
        elsif @http3
          Repeater::H3Engine.send(bytes, scheme: @origin.scheme, host: @origin.host,
            port: @origin.port, verify_upstream: @verify, sni: @sni, timeout: @timeout,
            overrides: @overrides, preserve_field_case: @preserve_field_case,
            tls_preset: @tls_preset, sse: @sse)
        elsif @http2
          Repeater::H2Engine.send(bytes, scheme: @origin.scheme, host: @origin.host,
            port: @origin.port, verify_upstream: @verify, sni: @sni, timeout: @timeout,
            overrides: @overrides, preserve_field_case: @preserve_field_case,
            tls_preset: @tls_preset, sse: @sse)
        else
          Repeater::Engine.send(bytes, scheme: @origin.scheme, host: @origin.host,
            port: @origin.port, verify_upstream: @verify, sni: @sni, timeout: @timeout,
            overrides: @overrides, tls_preset: @tls_preset, sse: @sse)
        end
      # `bytes` here is the message, not the template `Job` carried: the two passes above
      # changed it. `Fuzz::Result#request` — the row a surface prints and the Repeater seeds
      # from — deliberately keeps the TEMPLATE (an overlay baked into a seed would pin an
      # identity the slot is supposed to apply per send), so the wire rides separately, for
      # the recorder alone. See `Fuzz::HistoryRecord`.
      note_unset(unset, result)
      result.with_wire(bytes)
    end

    # A send gori refused before the socket: counted, and the first reason kept.
    private def refused(err : String) : Repeater::Result
      @blocked += 1
      @blocked_reason ||= err
      Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err)
    end

    # One WebSocket variation — see `Backend#send_ws`. Mirrors `send` above pass for pass, and
    # `Repeater::Sender#send_ws` seam for seam; where the two differ, the reason is named.
    def send_ws(handshake : Bytes, frames : Array(WsFrame),
                verbatim : Array({Int32, Int32})?) : {Repeater::Result, WsOutcome}
      # PROVENANCE by widening, exactly as `send` does it: on an evidence run no byte of the
      # handshake was authored by anyone, so the caller's exclusion grows to the whole buffer.
      # The FRAMES carry provenance individually (`WsFrame#evidence`) because the two
      # populations mix in one script — a `--message` override sits beside seeded rows.
      verbatim = Backend.all_verbatim(handshake) if literal?
      if err = @outbound.admit # before the refresh and the mint, as in `send`
        return {refused(err), WsOutcome.failed}
      end
      before_send_refresh
      ws_gen = generation
      unset = unset_bind(handshake, verbatim) +
              frames.reject(&.evidence).flat_map { |f| unset_bind(f.payload, f.payload_spans) }
      wire = expand_send(handshake, verbatim, ws_gen)
      # The handshake takes the session-slot overlay and the frames do not. It IS an HTTP
      # request head — the session a WebSocket rides is chosen there — while a frame has no
      # header lines for a header-only overlay to write. `Repeater::Sender#send_ws` draws the
      # line in the same place and for the same reason.
      wire = Gori::Env.overlay_slot(wire, ws_gen) if @slot_overlay
      # A handshake gets no hints (`ClientHints.apply` says why); called so this seam holds the
      # same pair as every other and a later answer lands here too.
      wire = Gori::Env.client_hints(wire, ws_gen) if @expand_bindings
      if err = @outbound.sweep_block(@origin.scheme, @origin.host, Gori::Outbound.request_target(wire), @origin.port)
        @outbound.refund(1)
        return {refused(err), WsOutcome.failed}
      end
      msgs = frames.map do |f|
        payload = f.evidence || !@expand_bindings ? f.payload : Gori::Env.expand_bindings_frame(f.payload, f.payload_spans, generation: generation)
        # `f.shape` rides along. Rebuilding without it silently resets every frame a binding
        # touched back to FIN=1 / RSV=0 / fresh-mask — the one defect
        # `Repeater::Sender#expand_messages` names in its own comment.
        Repeater::WsEngine::OutMsg.new(f.opcode, payload, f.shape, f.evidence)
      end
      res = Repeater::WsEngine.send(wire, msgs,
        scheme: @origin.scheme, host: @origin.host, port: @origin.port,
        verify_upstream: @verify, sni: @sni, idle: @ws_idle,
        overrides: @overrides, keep_key: @ws_keep_key, tls_preset: @tls_preset, deflate: @ws_deflate)
      if note = res.note || res.truncated
        @ws_notes += 1
        @ws_note_reason ||= note
      end
      # `inbound_count` only when the socket actually opened: on a refused handshake there is no
      # transcript, and reporting `0 frames` would state that the origin answered nothing rather
      # than that nothing was ever asked. See `WsOutcome#frames_in`.
      frames = res.upgraded? ? inbound_count(res) : nil
      # `sent_head` over `wire`: `WsEngine` rewrites the handshake (fresh key, no extensions)
      # before writing it, and the stored wire is the request the server's Accept answers.
      result = adapt_ws(res).with_wire(res.sent_head || wire)
      note_unset(unset, result)
      {result, WsOutcome.new(res.close_code, frames, res.note, res.truncated)}
    end

    # A `WsEngine::Result` in the shape `Fuzz::Matcher` already reads, so the matcher needs no
    # WebSocket branch at all: status/length/words/lines, `--mr`/`--fr`, `--mh` and `--extract`
    # keep their one implementation.
    #
    #   head → the handshake response head, so `status` is the 101 and `--mh
    #          'sec-websocket-accept'` works. Parsed, not hand-built.
    #   body → the INBOUND payloads concatenated, which is what a WS response IS to a matcher.
    #
    # Two judgement calls, both load-bearing:
    #
    # * `[gori]` NOTICE rows are EXCLUDED from the body. `WsEngine`'s drain appends synthetic
    #   advisory rows into `messages` (a cap it tripped, a control-frame flood it parked), and
    #   concatenating those would let `--mr` match gori's own sentence and report a finding the
    #   origin never sent. `Proxy::WS.notice?` is the same predicate the seed side filters with.
    # * `incomplete` ← `truncated`, and `timed_out` stays FALSE. "The captured transcript is
    #   short of what the server sent" is exactly what `incomplete?` already means, so it gets
    #   the existing field rather than a second spelling. `timed_out` would be wrong: a WS drain
    #   ends on idle BY DESIGN, so setting it would fire on every healthy session and make
    #   `CLI::Run.incomplete_reason` blame a stall that never happened.
    private def adapt_ws(res : Repeater::WsEngine::Result) : Repeater::Result
      head = res.handshake_head
      resp = head.empty? ? nil : (Proxy::Codec::Http1.parse_response_head(head) rescue nil)
      body = IO::Memory.new
      # An undecodable compressed frame remains in the transcript as evidence, not matchable text.
      res.messages.each { |m| body.write(m.payload) if inbound_data?(m) } unless res.error
      Repeater::Result.new(head, body.to_slice, resp, res.duration_us, res.error,
        !res.truncated.nil?, delivered: res.upgraded?)
    end

    # Inbound DATA rows — the count a row reports as `ws_frames_in`, and exactly the population
    # `adapt_ws` concatenates into the body, so the two can never describe different frames.
    private def inbound_count(res : Repeater::WsEngine::Result) : Int32
      res.messages.count { |m| inbound_data?(m) }
    end

    # Is this transcript row inbound RESPONSE CONTENT?
    #
    # Exclusions: each is a body the matcher must not see:
    #
    # * OUTBOUND rows. The transcript interleaves both directions; concatenating `out` would put
    #   the payload gori just sent into the body it is matched against, so every `--mr` naming
    #   the payload would self-match.
    # * CONTROL frames (§5.5, opcode ≥ 8). A CLOSE's payload is a 2-byte status code plus an
    #   optional reason and a PING's is keepalive filler — none of it is the origin ANSWERING.
    #   Measured before this guard: a clean `1000 Normal` close appended `\x03\xE8` to every
    #   body, so `length` was 2 bytes long on every row and an exact-length matcher never fired.
    #   The close code is not lost — it rides `WsOutcome#close_code`, where a matcher can use it
    #   as the discriminator a constant 101 cannot be.
    # * gori's own `[gori] …` NOTICE rows. `WsEngine`'s drain appends these synthetic advisories
    #   when a cap trips; they are diagnostics gori wrote ABOUT the socket, so letting one into
    #   the body would let `--mr` report a finding the origin never sent. Same predicate the
    #   seed side filters with (`CLI::Run.ws_seed_rows`).
    private def inbound_data?(m : Repeater::WsEngine::Message) : Bool
      # An incomplete compressed message is wire evidence, not decoded response content.
      return false if @ws_deflate && m.shape.rsv & 4 != 0 && m.wire_payload.nil?
      m.direction == "in" && m.opcode < Gori::Proxy::WS::OP_CLOSE && !Gori::Proxy::WS.notice?(m.payload)
    end

    def close : Nil
      @pool.try(&.close_all)
    end

    def http2? : Bool
      @http2
    end

    def http3? : Bool
      @http3
    end

    def pooled? : Bool
      !@pool.nil?
    end

    def extra_requests : Int64
      (@pool.try(&.stale_retries) || 0_i64) + @race_warmups
    end

    # Same-connection group send for the active smuggling/desync probe. Unlike `send`, the whole
    # group MUST ride ONE dedicated socket (a desync induced by member N shows up only in member
    # N+1's response), so this routes to `Repeater::Engine.send_pipeline`, which dials one socket
    # and retires it on the first error/incomplete exchange. That deliberately BYPASSES the
    # keep-alive `ConnPool` (`reusable_request?` refuses CL+TE / obfuscated payloads by design —
    # exactly the bytes this carries) and never touches `Fuzz::ContentLength.sync`: the caller owns
    # the framing (a deliberately wrong Content-Length is the whole point), so nothing rewrites it.
    def send_pipeline(requests : Array(Bytes), timeout : Time::Span? = nil) : Array(Repeater::Result)
      return [] of Repeater::Result if requests.empty?
      # send_pipeline frames HTTP/1.1 only (`Repeater::Engine.send_pipeline` is h1). h2 multiplexes
      # its own connection per send with separate stream-state rules, so a "same socket" group is
      # meaningless there — DEGRADE to the per-member default (each on its own h2 connection via
      # `send`, still gated, still one Result per request in order). The rule pre-filters to
      # HTTP/1.1 anyway, so this is a belt-and-braces guard, not a hot path.
      return super if @http2 || @http3
      # The budget's slots before the refresh and the mint, as in `send`.
      if err = @outbound.admit(requests.size)
        @blocked += requests.size
        @blocked_reason ||= err
        return requests.map { Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err) }
      end
      before_send_refresh
      # WIRED FIRST, then gated — `Repeater::Sender#send_group`'s discipline, and for its
      # reason. This ran the seam once to read each target and AGAIN to build the bytes, which
      # is only the same answer while expansion is idempotent: a `$GEN.*` in a request line
      # mints a new value per pass, so the gate judged a target the socket never got. One pass
      # per member, and the verdict is taken on the bytes the pipeline will write.
      reqs = requests.map do |b|
        gen = generation
        pipeline_member(b, gen)
      end
      # GROUP-GATE, sweep-side, mirroring `Repeater::Sender#group_refusal`: one blocked member
      # refuses the WHOLE batch and returns all-error Results — a group is one connection
      # carrying a deliberate sequence, so a partial send would be a misleading half-probe.
      reqs.each do |req|
        if err = @outbound.sweep_block(@origin.scheme, @origin.host,
             Gori::Outbound.request_target(req), @origin.port)
          @outbound.refund(requests.size)
          @blocked += requests.size
          @blocked_reason ||= err
          return requests.map { Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err) }
        end
      end
      results = Repeater::Engine.send_pipeline(reqs, scheme: @origin.scheme, host: @origin.host,
        port: @origin.port, verify_upstream: @verify, sni: @sni,
        timeout: timeout || @timeout, overrides: @overrides, tls_preset: @tls_preset)
      # A member skipped after the connection died never went out: its slot comes back.
      skipped = results.count(&.error.== Repeater::Engine::PIPELINE_SKIPPED)
      @outbound.refund(skipped) if skipped > 0
      results.map_with_index { |r, i| reqs[i]?.try { |w| r.with_wire(w) } || r }
    end

    # The real transport for `Backend#send_race` (see there for the contract).
    #
    # HTTP/1.1 holds the last byte back on a connection per member. HTTP/2 and HTTP/3 carry the
    # group as streams of ONE connection and release every final frame in a single packet, so
    # there is no per-connection latency for a warm-up to even out and none is sent.
    #
    # One member is a send: the last group of a sweep holds whatever payloads were left.
    def send_race(jobs : Array(Job), warmup : Bytes? = nil, timeout : Time::Span? = nil) : Array(Repeater::Result)
      return [] of Repeater::Result if jobs.empty?
      return [send(jobs[0].bytes, jobs[0].payload_spans)] if jobs.size == 1
      warmup = nil if framed?

      # Every member and every warm-up is a request against the project budget, admitted before
      # the group is dialled so the race window itself never waits — and before the refresh and
      # the mint, as in `send`. A refusal below hands the slots back.
      each = warmup ? 2 : 1
      if err = @outbound.admit(jobs.size * each)
        return refused_group(jobs.size, err)
      end

      # A refresh happens BEFORE the group is dialled, never between warm-up and release: the
      # race's whole premise is that nothing else happens in that window.
      before_send_refresh
      unset = jobs.uniq(&.bytes.to_unsafe).flat_map { |j| unset_bind(j.bytes, j.payload_spans) }
      wires = race_wires(jobs)
      # Nothing to hold back — degrade rather than slice a negative/empty tail. Never hit by a
      # real HTTP request (always well over 2 bytes); a defensive floor for a hand-built Job.
      if wires.any? { |w| w.size < 2 }
        @outbound.refund(jobs.size * each) # each member admits its own in the per-member default
        return super
      end

      # The WARM-UP is a second, DIFFERENT request on every one of these sockets, so it needs
      # its own decision: both Layer-2 predicates are path-sensitive, and gating only the race
      # request let an operator's `--race-warmup` reach a path their EXCLUDE rule (or the
      # Sandbox allowlist) carves out. Read off the RAW bytes because raw is exactly what the
      # socket gets: the warm-up is documented as sent verbatim (no `§…§`, no Env expansion).
      # It refuses the WHOLE group: a partially-warmed race proves nothing.
      if err = warmup.try { |w| wire_block(w) }
        @outbound.refund(jobs.size * each)
        return refused_group(jobs.size, err)
      end

      # A refused MEMBER only leaves the group. In a payload sweep one payload can name an
      # excluded path, and the others are still the test; identical copies are all refused alike.
      results = Array(Repeater::Result?).new(jobs.size, nil)
      live = [] of Int32
      wires.each_with_index do |wire, i|
        (err = wire_block(wire)) ? (results[i] = refused(err)) : live << i
      end
      @outbound.refund((jobs.size - live.size) * each) if live.size < jobs.size
      release_live(jobs, wires, live, warmup, timeout || @timeout).each_with_index do |r, k|
        results[live[k]] = r
        note_unset(unset, r)
      end
      results.map { |r| r || Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "race: no result") }
    end

    # Release the members the gate let through, whose budget slots are already taken.
    private def release_live(jobs : Array(Job), wires : Array(Bytes), live : Array(Int32),
                             warmup : Bytes?, timeout : Time::Span?) : Array(Repeater::Result)
      return [] of Repeater::Result if live.empty?
      if live.size == 1
        @outbound.refund(warmup ? 2 : 1) # `send` takes its own
        return [send(jobs[live[0]].bytes, jobs[live[0]].payload_spans)]
      end
      group = live.map { |i| wires[i] }
      if framed?
        results = single_packet(group, timeout)
        refund_unraced(results, 0)
        return results.map_with_index { |r, k| r.with_wire(group[k]) }
      end

      # The last-byte-sync mechanics (dial per member, per-conn warm-up +
      # `ConnPool.reusable_response?` retirement, `< 2` live refusal, the tight release loop, the
      # fan-out read, `with_wire`) are `Repeater::Engine.race_h1`, shared with the Repeater's own
      # multi-endpoint race (#1236). Only the fuzz-specific pre-work stays here, and the
      # `@race_warmups` tally (each warm-up is a real wire send, reported via `extra_requests`).
      warmed = 0
      results = Repeater::Engine.race_h1(group,
        scheme: @origin.scheme, host: @origin.host, port: @origin.port,
        verify_upstream: @verify, sni: @sni, timeout: timeout,
        overrides: @overrides, tls_preset: @tls_preset,
        warmup: warmup, on_warmup: -> { @race_warmups += 1; warmed += 1; nil })
      refund_unraced(results, warmup.nil? ? 0 : group.size - warmed)
      results
    end

    # Each member as it goes out. Copies of ONE request are wired once, so a `$GEN` value in it
    # is the same on every connection; distinct requests each resolve their own.
    private def race_wires(jobs : Array(Job)) : Array(Bytes)
      first = jobs[0].bytes
      if jobs.all? { |j| j.bytes.to_unsafe == first.to_unsafe && j.bytes.size == first.size }
        wire = race_wire(jobs[0])
        return Array.new(jobs.size) { wire }
      end
      jobs.map { |j| race_wire(j) }
    end

    private def framed? : Bool
      @http2 || @http3
    end

    # Why the Layer-2 gate refuses these wire bytes, or nil.
    private def wire_block(wire : Bytes) : String?
      @outbound.sweep_block(@origin.scheme, @origin.host, Gori::Outbound.request_target(wire), @origin.port)
    end

    # A group gori refused before the socket: every member counted, and the first reason kept.
    private def refused_group(size : Int32, err : String) : Array(Repeater::Result)
      @blocked += size
      @blocked_reason ||= err
      Array(Repeater::Result).new(size) { Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err) }
    end

    # `race_h1`'s twin where the group shares one connection.
    private def single_packet(wires : Array(Bytes), timeout : Time::Span?) : Array(Repeater::Result)
      if @http3
        Repeater::H3Engine.single_packet(wires, scheme: @origin.scheme, host: @origin.host,
          port: @origin.port, verify_upstream: @verify, sni: @sni, timeout: timeout,
          overrides: @overrides, preserve_field_case: @preserve_field_case, tls_preset: @tls_preset)
      else
        Repeater::H2Engine.single_packet(wires, scheme: @origin.scheme, host: @origin.host,
          port: @origin.port, verify_upstream: @verify, sni: @sni, timeout: timeout,
          overrides: @overrides, preserve_field_case: @preserve_field_case, tls_preset: @tls_preset)
      end
    end

    # Slots for requests a race never put on the wire come back: a member withdrawn for too few
    # live connections (its last byte never written), and a warm-up whose connection never dialled.
    private def refund_unraced(results : Array(Repeater::Result), unwarmed : Int32) : Nil
      unsent = unwarmed + results.count { |r| r.error.try(&.starts_with?(Repeater::Engine::RACE_UNDERFILLED)) }
      @outbound.refund(unsent) if unsent > 0
    end
  end

  # A decorator over another Backend. `origin` and every reporting predicate are DELEGATED,
  # not defaulted: a wrapper is what the Engine holds, so a `Backend#blocked` that stopped at
  # the outermost layer would report 0 for every gated run there is, and a default
  # `extra_requests` would hide every re-send the pool underneath it made. `evidence?` for that
  # same reason once more (see `Backend#evidence?`): a `false` stopping at a wrapper would make
  # the run's provenance unreadable from the outside and let a spec assert the wrong thing.
  # A subclass overrides the two-argument `send`, which the one-argument form forwards to.
  abstract class WrapperBackend < Backend
    def initialize(@inner : Backend)
    end

    def origin : Origin
      @inner.origin
    end

    delegate blocked, blocked_reason, extra_requests, evidence?, http2?, http3?, pooled?,
      ws_notes, ws_note_reason, unresolved_bind, close, to: @inner

    def resend_veto=(veto : Proc(String?, String?)) : Nil
      @inner.resend_veto = veto
    end

    def send(bytes : Bytes) : Repeater::Result
      send(bytes, nil)
    end

    abstract def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
  end

  # Enforces a HARD ceiling on the total number of real network sends. Wraps any Backend
  # and, past the cap, returns a benign error Result WITHOUT touching the network — so
  # retries, redirect hops, and baseline calibration all count against `max_requests`,
  # unlike a dispatch-only check (which counts one-per-payload and overshoots). A nil or
  # non-positive cap is a pass-through no-op. (Shared by the fuzzer and the param-miner.)
  class CappedBackend < WrapperBackend
    include Gori::RequestMacro::Budget

    # Stable error string so run_one can skip retries on a permanent budget stop. It IS the
    # macro's `BUDGET_ERROR`: a candidate the macro could not pay for must read exactly like one
    # the cap refused, or the engines would retry the one and not the other.
    CAP_ERROR = Gori::RequestMacro::BUDGET_ERROR

    getter sent : Int64 = 0_i64

    # Once a `reserve` could not fit, the budget is spent for good. `refund` gives back a charge
    # for a request that never left, and that must not reopen a budget the next macro epoch
    # already could not pay for: the Miner stops only on `cap_reached?`, so a refund that
    # un-trips it keeps dispatching and marks every remaining name tested (#1350).
    @reserve_short = false

    # `Gori::RequestMacro::Budget` — claim `n` requests for a request-time macro's steps (#1350).
    # The steps are real traffic at the target, so they are charged to the same counter the
    # candidates are, and `Progress#requests` (which reads it) counts them; refused whole when
    # they would not fit, exactly as `send_race` refuses a group.
    def reserve(n : Int64) : Bool
      if (c = @cap) && c > 0 && @sent + @resent + n > c
        @reserve_short = true
        return false
      end
      @sent += n
      true
    end

    # `Gori::RequestMacro::Budget` — the charge for a request that was counted and never sent.
    # Does not clear `@reserve_short`: see that ivar.
    def refund(n : Int64) : Nil
      @sent = Math.max(@sent - n, 0_i64)
    end

    # Pooled stale re-sends this cap admitted (`Repeater::Pool#resend_gate`). Charged to the CAP
    # and not to `sent`, which counts calls: a run REPORTS the re-sends through
    # `extra_requests`, so adding them to `sent` too would count each one twice.
    @resent = 0_i64

    def initialize(@inner : Backend, @cap : Int64?)
      @inner.resend_veto = ->(budget : String?) { charge_resend(budget) }
    end

    # Waits for the run's next rate slot, which a re-send takes like any other request: false when
    # the run was stopped in the wait.
    property resend_slot : Proc(Bool)? = nil

    private def charge_resend(budget : String?) : String?
      if budget
        @budget_refusal ||= budget unless budget == Gori::Outbound::BUDGET_STOPPED_ERROR
        return budget
      end
      return CAP_ERROR if cap_reached?
      @resent += 1 # before the wait, in which another send could take the last of the cap
      return nil if @resend_slot.try(&.call) != false
      @resent -= 1
      Gori::Outbound::BUDGET_STOPPED_ERROR
    end

    # The project request budget's refusal (#1601), once one came back: that budget is shared
    # by every run on the project, so it refuses every later send too, and the run ends here
    # exactly as it does on its own cap — every engine already halts on `cap_reached?`.
    getter budget_refusal : String? = nil

    # Requests the cap still holds, or nil for a run without one.
    def room : Int64?
      (c = @cap) && c > 0 ? {c - @sent - @resent, 0_i64}.max : nil
    end

    def cap_reached? : Bool
      return true if @reserve_short || @budget_refusal
      (c = @cap) && c > 0 ? @sent + @resent >= c : false
    end

    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      return Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, CAP_ERROR) if cap_reached?
      @sent += 1
      settle(@inner.send(bytes, verbatim))
    end

    # Sends handed back by `settle`: `sent + refused` is every call the inner backend took.
    getter refused : Int64 = 0_i64

    # A send the scope gate or the project budget refused never left gori: hand back its charge
    # (`sent` is the wire count, and what `max_requests` is spent on). Charged, two refused
    # payloads ended a `max_requests: 2` run that had sent nothing. A budget's refusal latches,
    # since it holds for every later send; the gate's is about one request.
    private def settle(r : Repeater::Result) : Repeater::Result
      e = r.error
      return r unless Gori::Outbound.permanent_refusal?(e)
      @sent -= 1
      @refused += 1
      # A stop ending the wait is the operator's stop, not the budget's refusal.
      if e && Gori::Outbound.budget_refusal?(e) && e != Gori::Outbound::BUDGET_STOPPED_ERROR
        @budget_refusal ||= e
      end
      r
    end

    # NOT a default delegation to `send` per-member: `Fuzz::Engine` ALWAYS wraps its backend
    # in `CappedBackend` (unlike `send_pipeline`, whose only caller — Probe Active — never
    # holds one), so without this explicit override, `send_race` would silently resolve to
    # `Backend`'s inherited default and degrade to N independent, unsynchronized sends: it
    # would compile, run, and return a plausible-looking result — and never actually race
    # anything. See `spec/fuzz/race_spec.cr`'s CappedBackend regression case.
    #
    # The cap is enforced per GROUP, not per connection within one: splitting a race group at
    # a budget boundary mid-release would corrupt the synchronization the primitive exists to
    # provide, so a group that would END over cap is refused whole, before any dial — judged
    # against what the group puts on the wire, one warm-up per connection included (#1204).
    # `Plan.build` refuses such a run up front; this holds the line for any other caller. The
    # warm-ups are not CHARGED to `sent`: like a ConnPool re-send they happen inside this one
    # call and are reported after the fact via `extra_requests` (see `Sender#send_race`). They
    # are charged to the CAP, which the next group of a sweep is judged against.
    def send_race(jobs : Array(Job), warmup : Bytes? = nil, timeout : Time::Span? = nil) : Array(Repeater::Result)
      return [] of Repeater::Result if jobs.empty?
      # No warm-up goes out over h2/h3: the group shares one connection there.
      wire = jobs.size.to_i64 * (warmup && !field_framed? ? 2 : 1)
      if (c = @cap) && c > 0 && @sent + @resent + wire > c
        return jobs.map { Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, CAP_ERROR) }
      end
      @sent += jobs.size
      extra = @inner.extra_requests
      results = @inner.send_race(jobs, warmup: warmup, timeout: timeout)
      @resent += @inner.extra_requests - extra
      results.each { |r| settle(r) } # one charge per member, as `@sent` took them
      results
    end

    # NOT a default delegation, for exactly the reason `send_race` above is not: `Fuzz::Engine`
    # ALWAYS wraps its backend in this, so without an explicit override every WebSocket run
    # would resolve to `Backend#send_ws`'s erroring default and report "this backend cannot send
    # a WebSocket session" on every row, with a live `Sender` sitting one layer down.
    #
    # ONE charge per SESSION, not per frame. The cap is a request budget a tester works against,
    # and a WS session is one connection and one handshake however many frames ride it — the
    # same accounting `send_race` uses for a group.
    def send_ws(handshake : Bytes, frames : Array(WsFrame),
                verbatim : Array({Int32, Int32})?) : {Repeater::Result, WsOutcome}
      if cap_reached?
        return {Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, CAP_ERROR), WsOutcome.failed}
      end
      @sent += 1
      pair = @inner.send_ws(handshake, frames, verbatim)
      settle(pair[0])
      pair
    end
  end

  # Applies the `Gori::Outbound` gate to a backend the caller INJECTED (Probe Active lets
  # a scan drive the rules through a supplied Backend). `Sender` gates itself, so this is
  # only for the non-Sender case — it is never stacked on one, and both use the same
  # `Outbound#sweep_block` decision, so the gate can't drift between the two paths.
  class GatedBackend < WrapperBackend
    # This gate's own refusals, not the inner backend's.
    getter blocked : Int64 = 0_i64
    getter blocked_reason : String? = nil

    def initialize(@inner : Backend, @outbound : Gori::Outbound)
    end

    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      if err = gate(bytes)
        return Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err)
      end
      @inner.send(bytes, verbatim)
    end

    # Gated on the HANDSHAKE's request target — that is the request this session actually puts
    # on the wire, and the origin it reaches. The frames carry no request line for
    # `Outbound.request_target` to read and no separate destination to judge.
    def send_ws(handshake : Bytes, frames : Array(WsFrame),
                verbatim : Array({Int32, Int32})?) : {Repeater::Result, WsOutcome}
      if err = gate(handshake)
        return {Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, err), WsOutcome.failed}
      end
      @inner.send_ws(handshake, frames, verbatim)
    end

    # The refusal for a request whose line is in `bytes`, counted; nil when it may go.
    private def gate(bytes : Bytes) : String?
      o = origin
      if err = @outbound.sweep_block(o.scheme, o.host, Gori::Outbound.request_target(bytes), o.port) || @outbound.admit
        @blocked += 1
        @blocked_reason ||= err
      end
      err
    end
  end

  # Runs a generator's jobs concurrently and streams events. Concurrency model
  # (single-threaded fiber scheduler — no `-Dpreview_mt` — so plain ivars need no
  # locking):
  #   dispatcher fiber  — owns the rate-limit clock; pulls jobs, paces, enqueues onto
  #                       the BOUNDED @jobs channel (which IS the concurrency cap:
  #                       a send blocks when all workers are busy → backpressure).
  #   worker fibers ×N  — receive a job, send it (with retries / redirects), build the
  #                       Result, push it to @events with a BLOCKING send (never drop).
  #   coordinator fiber — waits for all workers to finish, emits Done, closes @events.
  # Progress events are droppable (latest wins); Result/Done/Error are not.
  class Engine
    # Outbound rate limiting (rps / throttle_ms) over `@last_dispatch`.
    include Gori::Pacing

    EVENT_BUFFER = 256
    # The queued rows' share of memory, whatever their size (`ByteGate`).
    EVENT_BYTES = 32_i64 * 1024 * 1024
    # How long a drain that never waits may go between two `ProgressEvent`s (see `run`).
    PROGRESS_INTERVAL = 50.milliseconds
    MAX_CONCURRENCY   = 1000 # hard ceiling on worker fibers / channel capacity
    # A race group bypasses the bounded @jobs channel entirely (see `run_race`) — the
    # mechanism that gives every other mode its backpressure — so it needs its OWN ceiling,
    # clamped at the same deepest point MAX_CONCURRENCY already is.
    MAX_RACE_SIZE = 100
    # Synthetic baseline requests sent before the sweep when auto-calibration is on (see
    # calibrate_baseline). A single exact-match snapshot can't tell a target's ordinary
    # per-request variability apart from a genuine anomaly; a handful of staggered,
    # randomly-payloaded samples can, at the cost of this many extra sends up front — per
    # calibration set, and a sniper run keeps one per position (`Generator#calibration_size`).
    CALIBRATION_SAMPLES = Generator::CALIBRATION_SAMPLES

    # Thrown inside the captured generation block to halt it (a captured block can't
    # `break`). Unwinds the generator's iterator `ensure`s, so file fds still close.
    private class Halt < Exception
    end

    getter events : Channel(Event)

    # The CAP WRAPPER, not the raw Backend the caller passed: the engine always wraps (a nil
    # cap is a pass-through), and typing it as the wrapper is what lets `snapshot` publish
    # `CappedBackend#sent` — the true wire count — without a runtime `is_a?` at every read.
    @backend : CappedBackend
    @concurrency : Int32
    @stopped = false
    @jobs : Channel(Job)
    @finished : WaitGroup
    @sent : Int64
    @matched : Int64
    @errors : Int64
    # Rows that ended as a failure (`Progress#failed`), without the retry attempts `@errors` adds.
    @failed : Int64 = 0_i64
    # PAYLOAD-unit refusals, counted on the ENGINE rather than read off `@backend.blocked`. The
    # backend increments on EVERY refused `send` call, so a gate-refused payload that `--retries`
    # re-sent — and a redirect hop the gate refused — each bumped it, and `all_blocked`
    # (`sent>0 && blocked>=sent`, mcp/tools/fuzz.cr) then read true on a run where a payload came
    # back 200. Here it is exactly one increment per refused PAYLOAD (see `run_one`), the unit
    # that compares to `@sent`. The backend keeps its own per-call counter — the Miner
    # (miner/engine.cr) and the injected-backend Probe path read it and are out of this scope —
    # but the fuzz `snapshot` now publishes THIS one.
    @blocked : Int64
    @blocked_reason : String?
    # Why the run's own `stop_on` ended it (issue #1240), or nil for a run that reached its end,
    # was ^X'd, or hit the budget. Set ONCE in `record_result` — the first row that meets the
    # condition or takes the match count to `stop_after_matches` — and rides the `DoneEvent` so
    # the verdict is `Terminal::ConditionMet` rather than `stopped`. A run with no stop_on never
    # touches it, so nothing changes for one.
    @stop_reason : String?
    # The `Result#index` of that same row (issue #1270), set with `@stop_reason` and nowhere
    # else, so the two are nil together — see `DoneEvent#stop_index`.
    @stop_index : Int64?
    @dispatched : Int64
    # Jobs a worker is through with, whatever became of them, and the nudge that says one more
    # is (`budget_left?`).
    @jobs_done : Int64 = 0_i64
    @job_done : Channel(Nil) = Channel(Nil).new(1)
    @last_dispatch : Time::Instant
    @total : Int64?
    @total_computed : Bool
    @race_count : Int32?
    # A race with payloads to place: the sweep goes out in groups of `@race_count`.
    @grouped : Bool
    # The run's request-time macro (#1350), or nil for the run that has none — which is every run
    # there was. See `candidate_send`.
    @request_macro : Gori::RequestMacro::Lane?
    # The macro's abort is reported ONCE, however many workers see it.
    @macro_abort_sent : Bool = false
    # `check_unanswered`'s state: whether anything but a transport failure has come back, and
    # how many results in a row have been transport failures.
    @answered : Bool = false
    @unanswered : Int32 = 0
    @probing : Bool = false
    @limits : LimitGate
    # Rate-limited answers that were re-sent after a run-wide pause (`Config#limit_backoff?`).
    @backed_off : Int64 = 0_i64
    @timing = Timing.new
    # A row was counted since the last `ProgressEvent`, and when that one was made (`run`).
    @progress_due : Bool = false
    @progress_at : Time::Instant = Time.instant

    def initialize(@generator : Generator, @matcher : Matcher, backend : Backend, @config : Config,
                   @request_macro : Gori::RequestMacro::Lane? = nil)
      # Wrap so max_requests is a TRUE hard cap on real sends — retries, redirect hops and
      # baseline calibration all count, not just one-per-dispatched-payload (nil cap = no-op).
      @backend = CappedBackend.new(backend, @config.max_requests)
      # Clamp here (the deepest point) so no frontend can spawn an OOM-sized fiber +
      # channel fleet — the CLI's --concurrency is otherwise unbounded.
      conc = @config.concurrency.clamp(1, MAX_CONCURRENCY)
      @concurrency = conc
      @jobs = Channel(Job).new(conc)
      @events = Channel(Event).new(EVENT_BUFFER)
      @event_room = ByteGate.new(EVENT_BYTES)
      @finished = WaitGroup.new(conc)
      @sent = 0_i64
      @matched = 0_i64
      @errors = 0_i64
      @blocked = 0_i64
      @blocked_reason = nil.as(String?)
      @stop_reason = nil.as(String?)
      @stop_index = nil.as(Int64?)
      @dispatched = 0_i64
      @last_dispatch = Time.instant
      @total = nil.as(Int64?)
      @total_computed = false
      # Same deepest-point clamp as @concurrency above (see MAX_RACE_SIZE).
      @race_count = @config.race_count.try(&.clamp(1, MAX_RACE_SIZE))
      @grouped = !@race_count.nil? && @generator.payload_sets?
      @limits = LimitGate.new(@config.limit_pause, patience: @config.limit_pause * LIMIT_PATIENCE, waits: @config.limit_backoff?)
      @limits.stopped = -> { @stopped }
      @limits.slot = -> { pace(pace_interval) }
      @backend.resend_slot = -> { pace(pace_interval) }
      # The macro's steps are this run's traffic: charged to its budget, held to its rate, and
      # stopped when it is. The slot re-reads the interval each time, so a rate the operator
      # changes is the rate the steps keep too.
      @request_macro.try(&.attach(@backend, @limits, -> { @stopped }))
    end

    # The `$BIND` references this run's requests carried as text (`Backend#unresolved_bind`).
    def unresolved_bind : Array(String)
      @backend.unresolved_bind
    end

    # The run's macro lane, for a surface that reports it (`Plan#request_macro_info`) or the
    # tally it keeps.
    def request_macro : Gori::RequestMacro::Lane?
      @request_macro
    end

    # The worker count the engine actually runs at, after the deepest-point clamp — what a
    # macro's `Info#concurrency` is bounded by.
    def concurrency : Int32
      @concurrency
    end

    # The requests the run's macro adds to `total` candidates, for the huge-run gates
    # (`Fuzz.request_bound`); 0 without a macro.
    def macro_requests(total : Int64?) : Int64
      @request_macro.try(&.macro_requests(total, @race_count || 1)) || 0_i64
    end

    # Total request count (memoized). Computing it also opens/counts wordlists, which
    # surfaces a missing/unreadable file before any worker spawns. The total of a race of
    # copies is its group size; a grouped sweep's is the sweep's.
    def total : Int64?
      return @race_count.try(&.to_i64) if @race_count && !@grouped
      unless @total_computed
        @total = @generator.total
        @total_computed = true
      end
      @total
    end

    # Whether Config asked for auto-calibration. Surfaces that own their start path
    # (CLI, TUI) call `calibrate_baseline` themselves; MCP's job fiber asks this so the
    # documented `auto_calibrate` flag is not a silent no-op.
    def auto_calibrate? : Bool
      @config.auto_calibrate?
    end

    # The CLAMPED, effective race group size (nil for a non-race run). `Config#race_count` is
    # clamped to `MAX_RACE_SIZE` here at the deepest point, so a surface that SHOWS the count
    # (a preflight banner) must read this, not the raw request — the two disagree when the
    # operator asked for more connections than the ceiling allows.
    def race_count : Int32?
      @race_count
    end

    # Whether the run sends its payloads `race_count` at a time. False for an ordinary sweep,
    # and for a race of copies of one request.
    def grouped? : Bool
      @grouped
    end

    # A race with nothing to place: one group of copies of the request.
    private def copies? : Bool
      !@race_count.nil? && !@grouped
    end

    # What the run is called wherever it is listed: see `Fuzz.run_label`.
    def label : String
      Fuzz.run_label(@config.mode, @race_count, @grouped)
    end

    # Whether the matcher carries ANY match/filter predicate. A race run whose "matched" tally
    # is meaningless until a predicate names the success response reads this to decide whether
    # to nudge the operator toward one (see `CLI::Run.warn_fuzz_race`).
    def matcher_constrained? : Bool
      @matcher.constrained?
    end

    # Whether the run judges its responses at all (`Matcher#selective?`), i.e. whether its
    # `matched` tally counts anything. What a saved run records about itself.
    def selective? : Bool
      @matcher.selective? || auto_calibrate?
    end

    # Whether the run reads values out of each response (`extract`/`extractors`).
    def extracting? : Bool
      !@matcher.extractors.empty?
    end

    # How many calibration samples fit under `max_requests` while leaving one candidate — and,
    # when the run has a macro, the steps that candidate's epoch runs. Each sample is priced
    # the same way (`1 + Lane#macro_requests`), so a per-request macro cannot spend the cap on
    # samples and leave the sweep nothing. 0 means "skip calibration".
    private def calibration_samples : Int32
      wanted = @generator.calibration_size
      return wanted unless (cap = @config.max_requests) && cap > 0
      room = cap - calibration_hold
      return 0 if room <= 0
      wanted = Math.min(wanted.to_i64, room).to_i32
      return wanted unless lane = @request_macro
      while wanted > 0 && wanted.to_i64 + lane.macro_requests(wanted.to_i64) > room
        wanted -= 1
      end
      wanted
    end

    # What calibration leaves of `max_requests`: one candidate, and the steps its epoch runs.
    private def calibration_hold : Int64
      1_i64 + (@request_macro.try(&.macro_requests(1_i64)) || 0_i64)
    end

    # Seed the matcher's calibration set from CALIBRATION_SAMPLES synthetic,
    # randomly-payloaded requests (see Generator#calibration_requests and
    # Matcher.reflects_length?) — replaces the old single-snapshot baseline, which a
    # target with ANY legitimate per-request variability (a nonce, rotating content, a
    # reflected parameter) trivially defeated. Optional; call before `start`. Every
    # send routes through @backend like any other, so calibration sends still count
    # against a configured max_requests cap; under a tight cap, sample count is
    # trimmed so at least one send is left for the sweep itself (at max_requests=1
    # calibration is skipped entirely — the old `Math.max(cap - 1, 1)` still wanted 1
    # sample and left zero for the sweep, despite the comment promising the opposite).
    # A failed/empty calibration is non-fatal — auto_calibrate then simply suppresses
    # nothing. With a request-time macro, what is held back is one candidate plus the steps
    # its epoch runs (`calibration_samples`).
    #
    # The samples go out as the sweep does, paced here and sent by up to `concurrency` fibers.
    # One after another, a sniper run over 40 positions waited 120 round trips before its first
    # payload.
    def calibrate_baseline : Nil
      # A stop that landed before the run fiber's first tick (the TUI publishes `v.engine`
      # before spawning, so ^X can arrive here) must not open with a burst of real sends.
      return if @stopped
      # A race of copies has no payload sweep to calibrate against. `Generator#calibration_requests`
      # for a 0-position race template returns copies of the baseline — i.e. the race request
      # ITSELF — so calibrating would fire that side-effecting request up to CALIBRATION_SAMPLES
      # times BEFORE the timed attempt, the exact thing `race_warmup`'s doc forbids ("never the
      # race request itself … would perform its side effect once per connection before the timed
      # attempt"). The matcher's length-reflection baseline is meaningless for a group of N
      # byte-identical sends anyway, so skip it outright rather than special-case it downstream.
      return if copies?
      # A WebSocket run, for the same argument one line up. `Generator#calibration_requests`
      # returns nothing on a WS script, so this is belt-and-braces — but the reason is worth
      # having at the call site: a sample is a FULL session, and calibrating would perform the
      # script's side effects up to CALIBRATION_SAMPLES times before the sweep proper, which is
      # exactly what `Config#race_warmup`'s doc forbids. `Plan#ws_ignored_knobs` reports it.
      return if @generator.ws?
      wanted = calibration_samples
      return if wanted <= 0
      samples = Array(BaselineSample?).new(wanted, nil)
      jobs = Channel({Int32, Job, Int32}).new
      # A grouped race is timed against a target nothing else is talking to.
      lanes = @race_count ? 1 : Math.min(@concurrency, wanted)
      done = WaitGroup.new(lanes)
      lanes.times { |i| spawn(name: "fuzz-calibrate-#{i}") { calibration_lane(jobs, samples, done) } }
      begin
        feed_calibration(jobs, wanted)
      ensure
        jobs.close
        done.wait
      end
      @matcher.baseline = samples.compact
    rescue
      # a failed baseline is non-fatal — just skip calibration
    end

    private def feed_calibration(jobs : Channel({Int32, Job, Int32}), wanted : Int32) : Nil
      interval = pace_interval
      wanted.times do |i|
        # `stop` only sets the flag, which this loop never waits on, so the
        # remaining samples used to go out one by one AFTER the operator asked to stop — and
        # `pace` below widens that window to a full rate interval each (at rps 0.2, ~25s of
        # trailing sends under "stopping…"). `dispatch_loop` re-reads the flag every job for
        # the same reason; this is the same check at the phase that runs BEFORE it.
        #
        # Calibration samples are real requests at the target, sent before `start`'s dispatch
        # loop exists — so without the pace they were the one burst that ignored `--rate` outright.
        break if @stopped || !pace(interval)
        break unless request = @generator.calibration_request(i)
        jobs.send({i, request[0], request[1]})
      end
    end

    private def calibration_lane(jobs : Channel({Int32, Job, Int32}), samples : Array(BaselineSample?),
                                 done : WaitGroup) : Nil
      while work = jobs.receive?
        i, job, payload_len = work
        # A sample that raises is one fewer sample, and the feeder must still find a lane.
        samples[i] = calibration_sample(job, payload_len, samples.size) rescue nil
      end
    ensure
      done.done
    end

    private def calibration_sample(job : Job, payload_len : Int32, wanted : Int32) : BaselineSample?
      return nil if @stopped
      turn = LimitGate::Turn.new
      # Through the macro's gate like any candidate (#1350): a sample carries the same template,
      # so a baseline taken with a stale token would be a baseline of 403s, and every real
      # response would then differ from it.
      while raw = attempt(job, turn)
        # A limiter's answer is not the page: with six of them for a baseline, every answer the
        # sweep got once it had waited the limiter out was a hit. Re-sent within what the budget
        # can spare, and kept as it stands after that, since the sweep's rows may be that answer.
        break unless resend_limited?(raw, turn) { calibration_room?(wanted) }
      end
      return nil unless raw
      note_macro_abort
      return nil unless raw.error.nil?
      raw = reported_answer(raw, job)
      return nil unless raw.error.nil?
      sent = job.position.try { |pos| job.payloads[pos, 1]? } || job.payloads
      @matcher.sample(raw, payload_len, job.position, Shape.needles(job), sent.map(&.to_slice))
    end

    # Whether a re-send leaves the samples still to go out, and the sweep, their share. The
    # lanes may all re-send at once, which is `wanted` sends at most, each with the macro's steps.
    private def calibration_room?(wanted : Int32) : Bool
      return true unless room = @backend.room
      steps = @request_macro.try(&.macro_requests(wanted.to_i64)) || 0_i64
      room > wanted + steps + calibration_hold
    end

    # A sample measured on the same response the sweep reports. With redirects followed, a
    # baseline of the bare 3xx made every followed row look anomalous and the one payload whose
    # off-origin 302 is left unfollowed (an open redirect) look like the baseline. A grouped
    # sweep follows none, so its baseline must not either.
    private def reported_answer(raw : Repeater::Result, job : Job) : Repeater::Result
      return raw if !raw.error.nil? || @grouped || !@config.follow_redirects?
      follow_redirects(raw, job.bytes)[0]
    end

    def start : Nil
      begin
        total # pre-flight (may raise on a bad wordlist)
      rescue ex
        @events.send(ErrorEvent.new(ex.message || "fuzz setup error"))
        @events.send(DoneEvent.new(Progress.new(0, nil, 0, 0), false))
        @events.close
        return
      end
      if n = @race_count
        # A race group is ONE unit assembled and released together, and groups go out one after
        # another — no use for the ordinary dispatcher/worker-fleet/coordinator split, which
        # exists to stream INDEPENDENT jobs through bounded concurrency. See `run_race`.
        spawn(name: "fuzz-race") { run_race(n) }
      else
        spawn(name: "fuzz-dispatch") { dispatch_loop }
        @concurrency.times { |i| spawn(name: "fuzz-worker-#{i}") { worker_loop } }
        spawn(name: "fuzz-coord") { coordinate }
      end
    end

    # Blocking drain — for synchronous consumers (CLI, the MCP background fiber).
    #
    # `idle`, when given, runs each time the next event is not already queued, i.e. the drain
    # is about to block: a consumer flushes what it buffered there, so a row does not wait for
    # the NEXT event to show. It answers how long the drain may then block before asking
    # again (nil: until an event comes).
    #
    # `ProgressEvent` is made HERE, from the counters as they are now, and never queued: a
    # droppable event in a queue that is full keeps the OLDEST snapshot, so a sweep faster than
    # its consumer showed `256/60000` until the end, with an ETA to match. One comes when the
    # drain is about to wait, and every `PROGRESS_INTERVAL` while it does not.
    def run(idle : (-> Time::Span?)? = nil, & : Event ->) : Nil
      start
      @progress_at = Time.instant
      while ev = next_event(idle)
        case ev
        when ResultEvent then @event_room.release(ev.result.held_bytes)
        when DoneEvent   then @progress_due = false # it carries the final counters
        end
        yield ev
      end
    end

    private def next_event(idle : (-> Time::Span?)?) : Event?
      return progress_event if @progress_due && Time.instant - @progress_at >= PROGRESS_INTERVAL
      loop do
        select
        when ev = @events.receive?
          return ev
        else
        end
        return progress_event if @progress_due
        return @events.receive? unless wait = idle.try(&.call)
        select
        when ev = @events.receive?
          return ev
        when timeout(wait)
        end
      end
    end

    private def progress_event : ProgressEvent
      @progress_due = false
      @progress_at = Time.instant
      ProgressEvent.new(snapshot)
    end

    def stopped? : Bool
      @stopped
    end

    def stop : Nil
      @stopped = true
    end

    # ── fibers ─────────────────────────────────────────────────────────────────

    private def dispatch_loop : Nil
      interval = pace_interval
      # What calibration (and its macro steps) already spent, so the soft check stops queueing at
      # the budget that is really left.
      spent = @backend.sent
      @generator.each do |job|
        raise Halt.new unless budget_left?(spent)
        raise Halt.new unless pace(interval)
        @jobs.send(job)
        @dispatched += 1
      end
    rescue Halt
      # graceful stop or request cap reached
    rescue ex
      @events.send(ErrorEvent.new(ex.message || "fuzz generation error"))
    ensure
      @jobs.close
    end

    # Whether the run may take one more payload: the job count (cheap) and the hard real-send
    # ceiling, since retries and redirects can exhaust `CappedBackend` while `@dispatched` is
    # still under the cap.
    #
    # A payload the gate refuses costs nothing of `max_requests`, so a budget that payloads in
    # flight have all taken is not spent yet: the answer waits for one of them to come back.
    # That adds no time to the run, which ends when the same payloads do (`coordinate`).
    private def budget_left?(spent : Int64) : Bool
      cap = @config.max_requests.try { |c| c > 0 ? c : nil }
      until @stopped
        taken = @backend.cap_reached? || (cap && spent + @dispatched - @blocked >= cap)
        return !Fuzz.refused_out?(@blocked, cap) unless taken
        return false if @jobs_done >= @dispatched
        @job_done.receive
      end
      false
    end

    private def worker_loop : Nil
      while job = @jobs.receive?
        begin
          # On stop, drain the jobs still buffered in the channel WITHOUT sending them.
          # The channel is buffered to `conc` on top of `conc` busy workers, so without
          # this the operator's stop still fired ~2x concurrency of extra requests; now
          # only the requests already in-flight (inside run_one) finish, matching the
          # documented "in-flight requests finish".
          run_job(job) unless @stopped
        ensure
          # On every road out, or the dispatcher waits in `budget_left?` for a job that is over.
          @jobs_done += 1
          offer(@job_done, nil)
        end
      end
    ensure
      @finished.done
    end

    private def run_job(job : Job) : Nil
      result =
        begin
          # nil: the run was stopped while this candidate waited at the macro's gate — nothing
          # was sent, so there is no row to report (the drain above does the same for a job
          # that never left the queue).
          run_one(job)
        rescue ex
          # A raise here used to kill the worker outright. `@finished.done` still fires from
          # `worker_loop`'s ensure, so `coordinate` completes and the sweep reports Done with a
          # plausible count — while that payload's row is gone and concurrency is silently
          # down one for the rest of the run. Worse, if EVERY worker dies this way,
          # `dispatch_loop` is left parked on `@jobs.send` with no receiver and never reaches
          # its own `ensure @jobs.close`, leaking a fiber that holds the generator and its
          # open wordlist fds. Turn it into an ordinary errored row instead: `run_one` already
          # reports network failures that way, and this is the same thing one level out.
          @errors += 1
          @events.send(ErrorEvent.new(ex.message || "fuzz worker error"))
          nil
        end
      record_result(result) if result
    end

    # A race: groups of requests assembled and released together by `Backend#send_race`, then
    # reported through the ordinary Result/Progress pipeline so every existing surface (rows,
    # `--mc/--fc`, JSON/jsonl) renders them unchanged. A member `send_race` could not
    # assemble/release carries a `race: …`-prefixed error string in its Result rather than a new
    # field — see `Sender#send_race`.
    #
    # With payloads to place, the sweep's own requests go out `n` at a time, one group after
    # another. Without, there is one group: `n` copies of the baseline request.
    private def run_race(n : Int32) : Nil
      return if @stopped
      if @grouped
        send_groups(n)
      else
        base = @generator.baseline_request
        send_group(Array.new(n) { |i| Job.new(i.to_i64, [] of String, nil, base) })
      end
    rescue Halt
      # graceful stop or request cap reached
    rescue ex
      # The same channel `dispatch_loop` and `worker_loop` use: a raise here — `baseline_request`
      # forking an `exec:` chain that fails, a backend double that throws — used to leave the
      # fiber to the runtime's default handler and the consumer with a `Done` carrying `0 sent`
      # and no word about why, i.e. a race that silently did not run.
      @events.send(ErrorEvent.new(ex.message || "fuzz race error"))
    ensure
      @backend.close rescue nil
      @matcher.release_samples
      @events.send(DoneEvent.new(snapshot, @stopped, @stop_reason, @stop_index))
      @events.close
    end

    private def send_groups(size : Int32) : Nil
      group = [] of Job
      limit = size
      @generator.each do |job|
        raise Halt.new if @stopped || @backend.cap_reached? || Fuzz.refused_out?(@blocked, @config.max_requests)
        if group.empty?
          limit = group_limit(size)
          raise Halt.new if limit == 0
        end
        group << job
        @dispatched += 1
        next if group.size < limit
        send_group(group)
        group = [] of Job
      end
      send_group(group) unless group.empty? || @stopped
    end

    # How many members the next group may have: `size`, or what `max_requests` still holds. The
    # macro's steps and a warm-up per connection are charged to that cap too, so a remainder can
    # be too small for one more member; the reason then says what ended the run.
    private def group_limit(size : Int32) : Int32
      return size unless room = @backend.room
      room -= @request_macro.try(&.macro_requests(1_i64)) || 0_i64
      room //= 2 if warmed_up?
      return size if room >= size
      @blocked_reason = CappedBackend::CAP_ERROR if room <= 0
      room.clamp(0_i64, size.to_i64).to_i32
    end

    private def send_group(jobs : Array(Job)) : Nil
      return unless pace(group_interval(jobs.size))
      raws = race_send(jobs)
      # Its members left together, and it is over when the slowest has answered.
      released = sent_at(raws.max_of?(&.duration_us) || 0_i64)
      raws.each_with_index do |raw, i|
        # Never sent, so no row, as in `attempt`. A race of copies keeps it: it is the whole run.
        if @grouped && raw.error == CappedBackend::CAP_ERROR
          @blocked_reason = raw.error
          next
        end
        # A scope-gate refusal (Sandbox / an exclude rule) is a PAYLOAD-unit block, exactly as
        # `run_one` treats it on the sweep path — bump the ENGINE's `@blocked` so the "blocked ·
        # N refused before the socket" summary line fires and `all_blocked` reads true on a
        # 100%-refused race. Without this the whole group counted only as `@errors`, so a fully
        # gate-refused race read as "the target is down". `record_result` still tallies it in
        # `@errors` too, matching how a gate-refused sweep row is both blocked and errored.
        if gate_refused?(raw.error)
          @blocked += 1
          @blocked_reason ||= raw.error
        end
        note_answered(raw)
        result = @matcher.build(jobs[i], raw)
        result.sent_at_us = released
        result.group = Fuzz.group_of(result.index, @race_count || 1) if @grouped
        record_result(result)
      end
      note_macro_abort
    end

    # When a send that has just been answered went out.
    private def sent_at(duration_us : Int64) : Int64
      Time.utc.to_unix_ms * 1000 - duration_us
    end

    # The gap before the group after this one: a delay is the pause between groups, and a rate
    # is charged for every member and its warm-up.
    private def group_interval(size : Int32) : Time::Span?
      return unless interval = pace_interval
      return interval unless (rps = @config.rps) && rps > 0
      interval * (warmed_up? ? size * 2 : size)
    end

    # Whether each member of a race sends a warm-up of its own first. Over h2 and h3 the group
    # shares one connection, which takes none.
    private def warmed_up? : Bool
      !@config.race_warmup.nil? && !@backend.field_framed?
    end

    # One result row's bookkeeping — shared by `worker_loop` (one job per call) and
    # `run_race` (one race-group member per call).
    private def record_result(result : Result) : Nil
      @sent += 1
      @matched += 1 if result.matched?
      @timing.add(result)
      # A swallowed `¦chain` (the transform did not run, the payload went out raw) is an
      # error too — otherwise a sweep reports `0 errors` while sending the untransformed
      # payload. `||` not `+2`: one request is one error even if it both failed on the wire
      # AND carried a chain that could not run.
      if result.failed?
        @errors += 1
        @failed += 1
      end
      # Every SUPERSEDED attempt was a failed send too: `run_one` only re-sends after a
      # network error, so `resent_count` is exactly the count of earlier attempts that failed
      # and were replaced. The line above counts the FINAL result; without this one a POST
      # that failed twice and then succeeded on try 3 reported `0 errors` for two real network
      # failures. `resent_count` is 0 on the common path, so a clean run is byte-unchanged; and
      # it never double-counts the final attempt, which is the one the `||` above already saw.
      @errors += result.resent_count
      # BEFORE the blocking send, with no yield since `@matched` moved: this row's own
      # increment is the one being judged. After the send another worker could have matched in
      # between, and an `after_matches` stop then named the earlier row as the Nth (#1270).
      check_stop_condition(result)
      check_unanswered(result)
      @event_room.acquire(result.held_bytes)
      @events.send(ResultEvent.new(result)) # blocking — never drop a row
      @progress_due = true
    end

    # End the run when its `stop_on` is met — the separate condition matched this row, or the
    # run's own matchers have now hit `stop_after_matches` times (issue #1240). Called from
    # `record_result`, the ONE bookkeeping path both `worker_loop` and `run_race` share, so a
    # race group is covered too. `stop` here is exactly ^X: the dispatcher halts and in-flight
    # requests finish, so the run does not send a burst after it has already found its answer.
    #
    # `@stop_reason` is set once (the first row to trip it), which is what turns the verdict
    # into `Terminal::ConditionMet`; `@stop_index` names that row, in both branches — the
    # count branch's row is a plain match with `stop_hit?` false, and it is still the one the
    # run ended on. `stop_hit?` outranks the count so the reason names the sharper signal when
    # both hold on the same row.
    private def check_stop_condition(result : Result) : Nil
      return unless @stop_reason.nil?
      # Already stopped with no reason = an operator stop (^X, fuzz_stop) landed first. An
      # in-flight row that meets the condition afterwards must not relabel it `condition_met`.
      return if @stopped
      if result.stop_hit?
        @stop_reason = "stop condition met on result #{result.index} after #{@sent} sent"
      elsif (n = @config.stop_after_matches) && n > 0 && @matched >= n
        @stop_reason = "reached #{n} match#{n == 1 ? "" : "es"} on result #{result.index} after #{@sent} sent"
      else
        return
      end
      @stop_index = result.index
      stop
    end

    private def coordinate : Nil
      @finished.wait
      # Every worker has left run_one, so no fiber can be holding a checked-out socket:
      # release the keep-alive pool's parked ones instead of waiting for GC to finalize
      # them (a stopped 50-worker run would otherwise sit on 50 fds). `rescue nil` for the
      # same reason `Discover::Engine#orchestrate` guards its teardown: a raise here used to
      # skip the `@events.close` below, and a synchronous consumer (`Engine#run`, the CLI,
      # the MCP job fiber) sits in `while ev = @events.receive?` forever — which for MCP also
      # means `finalize_job` never runs, pinning the job at `:running` and blocking
      # `switch_project`/`delete_project` for the rest of the session.
      @backend.close rescue nil
      @matcher.release_samples
      @events.send(DoneEvent.new(snapshot, @stopped, @stop_reason, @stop_index))
    ensure
      # ALWAYS close, on every exit path: closing is what turns the consumer's blocking
      # `receive?` into a nil and lets it finish. `Channel#close` is idempotent.
      @events.close
    end

    # ── per-request ──────────────────────────────────────────────────────────────

    # One attempt at `job`, or nil when nothing left gori:
    #   * the run was stopped while every worker waited out a rate limit (`LimitGate#enter`), or
    #     while the candidate waited at a gate (`candidate_send`);
    #   * the budget refused it. Returning the cap marker as a retry's row read a dead origin
    #     as "the budget ran out", as in Discover/Miner/Sequencer's `send_with_retries`.
    # The payload spans ride with the bytes: `Sender` needs them to tell the operator's test
    # case from the template it was spliced into (see `Backend#send`). Through the
    # request-time macro's gate when the run has one (#1350), and per ATTEMPT: a retry is a
    # request, so a `request` cadence gives it a value of its own.
    #
    # The rate limit is waited out inside that gate: a candidate can queue at it for a while,
    # and one that waited before it left into a limit that began in the meantime.
    private def attempt(job : Job, turn : LimitGate::Turn) : Repeater::Result?
      raw = candidate_send do
        next unless @limits.enter(turn)
        @backend.send(job.bytes, job.payload_spans)
      end
      raw unless raw.nil? || raw.error == CappedBackend::CAP_ERROR
    end

    private def run_one(job : Job) : Result?
      if frames = job.ws_frames
        return run_one_ws(job, frames)
      end
      resent_count = 0
      turn = LimitGate::Turn.new
      # The last attempt that went out and is to be sent again, and how many failed before it.
      failed = nil.as(Repeater::Result?)
      failed_before = 0
      sent = nil.as(Int64?)
      loop do
        # nil: this attempt was never sent (`attempt`). A RETRY's earlier attempt was, so its
        # failure is still the row; a first attempt has no row at all, or `sent` and `errors`
        # counted a payload that never left.
        raw = attempt(job, turn)
        return failed.try { |f| answered_row(job, f, failed_before, sent) } unless raw
        sent = sent_at(raw.duration_us)
        # The macro failed, so the candidate was never sent. Its row stands in for it, is never
        # retried (the macro would only fail again, against the endpoint that just failed), and
        # is checked for the run-ending case.
        if Gori::RequestMacro.failed?(raw.error)
          note_macro_abort
          return @matcher.build(job, raw, resent_count: resent_count)
        end
        # A scope-gate refusal (Sandbox / an explicit exclude rule) is a PAYLOAD-unit block:
        # count it once HERE and return, never retry it. Two things depended on this together:
        #   * the OLD loop DID retry it — a gate error is not `CAP_ERROR` — so with `--retries N`
        #     the same refused payload re-ran N times, and each re-run bumped `@backend.blocked`
        #     again; `blocked` then climbed past `sent` and `all_blocked` read true on a run that
        #     never was fully blocked. Retrying is also pointless: the decision is stable within
        #     `Outbound::RELOAD_INTERVAL`, so a re-send only burns `retry_pause` and one request.
        #   * counting on the engine (not the backend) is what keeps a refused redirect HOP —
        #     which still bumps `@backend.blocked` — out of this tally, since only the PRIMARY
        #     send reaches this line. See the `@blocked` field comment.
        # Detected by the two exact strings `Outbound#sweep_block` returns and nothing else does,
        # so it is precise and race-free across worker fibers (no shared-counter delta to read).
        if gate_refused?(raw.error)
          @blocked += 1
          @blocked_reason ||= raw.error
          return @matcher.build(job, raw, resent_count: resent_count)
        end
        # Counted only when the re-send actually happens, so `resent_count` stays "attempts that
        # were superseded" and not "pauses that were slept". Each was a failed send, which
        # `worker_loop` adds to `errors`.
        if retry?(raw, job, resent_count)
          failed, failed_before = raw, resent_count
          resent_count += 1
          next
        end
        if resend_limited?(raw, turn)
          # Not a `resent_count`: that one is failed sends, and it is added to `errors`.
          failed, failed_before = raw, resent_count
          next
        end
        hops = 0
        raw, hops = follow_redirects(raw, job.bytes) if @config.follow_redirects? && raw.error.nil?
        return answered_row(job, raw, resent_count, sent, hops)
      end
    end

    # Whether a failed send is sent once more, after the pause and the rate slot it waits for here.
    # Not on a permanent max-requests stop: further send()s are refused too.
    #
    # And not after a STOP. `worker_loop` drains the queue without sending once the
    # operator stops the run, and the documented promise is "in-flight requests finish" —
    # a retry is a NEW request, so with `--retries 5 --retry-pause 1s` each busy worker kept
    # the origin under fire for five more sends and five more seconds after the stop (P5:
    # a stop stops). The attempt that already failed is reported as it stands.
    private def retry?(raw : Repeater::Result, job : Job, retried : Int32) : Bool
      return false unless retried < @config.retries && !@stopped && retryable?(raw) && !acted_on?(raw, job)
      sleep @config.retry_pause
      # A retry is a request, so it takes a rate slot like any other: spaced by the pause
      # alone, `--rate 5 --retries 4` put 25 a second on a target that had begun to drop
      # them. False is a stop that landed in either wait.
      pace(pace_interval)
    end

    # The row of a payload that went out, with the two things its answer does not carry.
    private def answered_row(job : Job, raw : Repeater::Result, resent_count : Int32,
                             sent : Int64?, redirects : Int32 = 0) : Result
      result = @matcher.build(job, raw, resent_count: resent_count)
      result.sent_at_us = sent
      result.redirects = redirects
      result
    end

    # How many of `Config#limit_pause` the target must have been shut for before the run takes
    # it for a lockout: a minute, which is the quota most limiters count in. The refusals after
    # that stand as the rows of their payloads.
    LIMIT_PATIENCE = 120

    # Whether `raw` is a rate-limited answer to wait out and send again (`LimitGate`). Every
    # answer is reported to the gate, limited or not. The block says whether there is room for one
    # more send at all.
    private def resend_limited?(raw : Repeater::Result, turn : LimitGate::Turn, & : -> Bool) : Bool
      unless raw.rate_limited?
        @limits.answered(turn) if raw.error.nil?
        return false
      end
      # The run's own rule asks for this answer (`--mc 429`, `--stop-on status:429`): it is the
      # row, as a timeout is under `--mt` (`retryable?`).
      return false if raw.response.try { |r| @matcher.names_status?(r.status) }
      @limits.limited(Pacing.asked_wait(raw), turn)
      return false unless !@stopped && @limits.patient?(turn) && yield
      @backed_off += 1
      true
    end

    private def resend_limited?(raw : Repeater::Result, turn : LimitGate::Turn) : Bool
      resend_limited?(raw, turn) { true }
    end

    # One WebSocket variation. The retry loop and the gate-refusal branch are `run_one`'s,
    # deliberately kept rather than simplified away: a dial or handshake failure is as
    # retryable as any other network error, and a refused handshake is a BLOCKED PAYLOAD UNIT
    # counted once, never retried — the same two facts, for the same reasons, on both paths.
    #
    # What is absent is `follow_redirects`. A WebSocket session ends in a 101 or an error;
    # there is no 3xx for a hop to follow, so calling it would be dead code that reads as if
    # redirect-following were a thing a WS run could do. `Plan#ws_ignored_knobs` says so once,
    # up front, instead.
    private def run_one_ws(job : Job, frames : Array(WsFrame)) : Result?
      attempts = 0
      resent_count = 0
      failed = nil.as({Repeater::Result, WsOutcome}?)
      loop do
        pair = ws_send(job, frames)
        return failed.try { |f| @matcher.build(job, f[0], resent_count: resent_count - 1).with_ws(f[1]) } unless pair
        raw, ws = pair
        # As in `run_one`: a budget-refused attempt sent nothing, so it answers with the failure
        # it was retrying, or with no row.
        if raw.error == CappedBackend::CAP_ERROR
          return failed.try { |f| @matcher.build(job, f[0], resent_count: resent_count - 1).with_ws(f[1]) }
        end
        if Gori::RequestMacro.failed?(raw.error)
          note_macro_abort
          return @matcher.build(job, raw, resent_count: resent_count).with_ws(ws)
        end
        if gate_refused?(raw.error)
          @blocked += 1
          @blocked_reason ||= raw.error
          return @matcher.build(job, raw, resent_count: resent_count).with_ws(ws)
        end
        # `@stopped` guard for the reason `run_one` gives: a retry is a new session, not an
        # in-flight one, and a stop must not open five more.
        if retryable?(raw) && attempts < @config.retries && !@stopped
          sleep @config.retry_pause
          if pace(pace_interval)
            attempts += 1
            resent_count += 1
            failed = pair
            next
          end
        end
        note_answered(raw)
        return @matcher.build(job, raw, resent_count: resent_count).with_ws(ws)
      end
    end

    # A group's member and a WebSocket session are not sent again for a rate limit, but the steps
    # of their macro wait at the gate, for as long as the target lets the run through.
    private def note_answered(raw : Repeater::Result) : Nil
      @limits.answered if raw.error.nil? && !raw.rate_limited?
    end

    # Whether a failed send is worth sending again. A permanent max-requests stop never is
    # (further sends are refused too), and — the case `--mt` added — neither is a TIMEOUT on a
    # run whose matcher reports timeouts as hits: that row is the finding, and re-sending it
    # buys another full timeout of wall clock, another request at the origin, and two extra
    # entries in the error tally for a payload the run is about to call a match.
    private def retryable?(raw : Repeater::Result) : Bool
      return false if raw.error.nil? || raw.error == CappedBackend::CAP_ERROR
      !(raw.timed_out? && @matcher.timeout_matchable?)
    end

    # Whether a send that failed part-way through its answer must not go out again: the origin
    # answered it, so it acted on it, and a second POST is a second order. Those of a method that
    # may be repeated do go again, for the rest of the body. Over HTTP/3 `delivered?` is also true
    # of a request that was sent and heard nothing, which is what `--retries` is for.
    private def acted_on?(raw : Repeater::Result, job : Job) : Bool
      return false unless raw.delivered? && (raw.response || !@backend.http3?)
      !Repeater::ConnPool.replayable?(Repeater::Engine.request_method(job.bytes))
    end

    # ── request-time macro (#1350) ───────────────────────────────────────────────

    # One candidate send, through the macro's gate when the run has one; nil when the run was
    # stopped while the candidate waited — at that gate or for the project budget — so nothing
    # was sent and there is nothing to report (a budget wait used to land as an errored,
    # "blocked" payload row).
    #
    # A refused candidate — the steps failed, or the run was already ended by them — comes back
    # as an ORDINARY errored `Repeater::Result` whose error carries `RequestMacro::ERROR_PREFIX`,
    # so it flows through the matcher, the counters and every surface's row as an error and can
    # never be mistaken for the target's answer. The gate holds the candidate for the whole send
    # (see `RequestMacro::Lane` for the epochs that makes true), so the block runs INSIDE it.
    private def candidate_send(& : -> Repeater::Result?) : Repeater::Result?
      r = if lane = @request_macro
            lane.around do |entry|
              if entry.send?
                yield
              elsif entry.cancelled?
                nil
              else
                Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, entry.error)
              end
            end
          else
            yield
          end
      r unless r && stopped_at_budget?(r)
    end

    # `candidate_send` for one WebSocket session.
    private def ws_send(job : Job, frames : Array(WsFrame)) : {Repeater::Result, WsOutcome}?
      pair = if lane = @request_macro
               lane.around do |entry|
                 if entry.send?
                   @backend.send_ws(job.bytes, frames, job.payload_spans)
                 elsif entry.cancelled?
                   nil
                 else
                   {Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, entry.error), WsOutcome.failed}
                 end
               end
             else
               @backend.send_ws(job.bytes, frames, job.payload_spans)
             end
      pair unless pair && stopped_at_budget?(pair[0])
    end

    # A race group is ONE unit for the macro: the steps run before the group is dialled, never
    # inside it, and its members share what they left (`Plan.build` refuses a cadence that could
    # not honour that). Nothing runs between the warm-up and the release.
    private def race_send(jobs : Array(Job)) : Array(Repeater::Result)
      lane = @request_macro
      return @backend.send_race(jobs, warmup: @config.race_warmup, timeout: @config.timeout) unless lane
      lane.around(jobs.size) do |entry|
        if entry.send?
          @backend.send_race(jobs, warmup: @config.race_warmup, timeout: @config.timeout)
        elsif entry.cancelled?
          [] of Repeater::Result
        else
          jobs.map { Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, entry.error) }
        end
      end
    end

    # The failures that mean nothing reached a listening origin: no connection, no TLS, no
    # name, or no response head before the timeout.
    UNANSWERED_CLASSES = {Shape::ErrorClass::Refused, Shape::ErrorClass::Timeout,
                          Shape::ErrorClass::Dns, Shape::ErrorClass::Tls}
    UNANSWERED_MIN = 10
    # Once something has answered, this many times the opening threshold must fail in a row:
    # three full waves, so a dropped burst or one slow stretch does not end a long sweep.
    UNANSWERED_WAVES = 3

    # End a run whose target is not answering: `max(concurrency, 10)` results in a row at the
    # start, or three times that mid-run, are all transport failures, and mid-run the template's
    # own request fails too (`alive?`). A hung origin otherwise
    # costs one timeout per payload, about 2 h for 5000, and a target that died at request 300
    # reported the other 4,700 as rows. Anything else that comes back (an HTTP status, any
    # other error) starts the count again. Never in a race of copies, which is sent whole; a
    # grouped sweep waits for a whole group. Ends like a macro abort: `stop`,
    # then the ErrorEvent every surface reads as failed.
    # A row the run's own matcher calls a hit is an answer too: under `--mt` a timeout IS the
    # finding (`retryable?`), and a sweep whose first payloads all slept ended as a dead target.
    private def check_unanswered(result : Result) : Nil
      return if @stopped || copies?
      unless klass = unanswered_class(result)
        @answered = true
        @unanswered = 0
        return
      end
      @unanswered += 1
      floor = {@race_count || @concurrency, UNANSWERED_MIN}.max
      return if @probing || @unanswered < (@answered ? floor * UNANSWERED_WAVES : floor)
      if @answered && alive?
        @unanswered = 0
        return
      end
      return if @stopped
      stop
      @events.send(ErrorEvent.new(unanswered_message(result, klass)))
    end

    # A transport failure the run may treat as silence. A matched row is an answer: under
    # `--mt` a timeout is the finding, and must not end the sweep as a dead target.
    private def unanswered_class(result : Result) : Shape::ErrorClass?
      return nil if result.matched? || !result.status.nil?
      klass = Shape.error_class(result.error)
      klass if klass && UNANSWERED_CLASSES.includes?(klass)
    end

    private def unanswered_message(result : Result, klass : Shape::ErrorClass) : String
      if @answered
        what = "target stopped answering: the last #{@unanswered} sends all failed"
        tail = "stopped; the payloads after them were not sent"
      else
        what = "target not answering: the first #{@unanswered} sends all failed"
        tail = "and nothing has answered — stopped; check the target's host, port and scheme"
      end
      "#{what} (#{klass.label}: #{result.error.to_s[0, 160]}) #{tail}"
    end

    # Whether the request the run started from still gets an answer. Mid-run the failures may
    # belong to the payloads and not the target: a WAF that drops them without a reply, or a
    # payload that sleeps past the timeout on a run with no `--mt`. One request per threshold,
    # through the same gate, budget and rate as a payload.
    private def alive? : Bool
      @probing = true
      return false unless pace(pace_interval)
      raw = candidate_send { @backend.send(@generator.baseline_request, nil) }
      !raw.nil? && raw.error.nil?
    rescue
      false
    ensure
      @probing = false
    end

    # End the run when the macro has ended it: a failure under `stop`, or too many in a row. The
    # ErrorEvent is what turns the run's verdict into `error` on every surface, so a run the
    # macro killed can never finish as a clean one; `stop` lets what is in flight complete.
    private def note_macro_abort : Nil
      return if @macro_abort_sent
      return unless (lane = @request_macro) && (reason = lane.abort_reason)
      @macro_abort_sent = true
      stop
      @events.send(ErrorEvent.new(reason))
    end

    # A send the SCOPE GATE refused before the socket, told apart from a network error by the
    # two exact strings `Outbound#sweep_block` returns (via `Sender#send`/`GatedBackend#send`).
    # Kept a string compare rather than a new `Repeater::Result` flag: that struct is shared with
    # every other engine and must not grow a fuzz-only field — the constants ARE the contract,
    # and they are matched in ONE place, `Outbound.permanent_refusal?`. The name stays local
    # because a gate refusal is a `@blocked` PAYLOAD UNIT on this path, which a cap stop is not
    # (see `run_one`) — so unlike the Miner/Sequencer wrappers this one must not fold the cap in.
    private def stopped_at_budget?(raw : Repeater::Result) : Bool
      @stopped && raw.error == Gori::Outbound::BUDGET_STOPPED_ERROR
    end

    private def gate_refused?(err : String?) : Bool
      Gori::Outbound.permanent_refusal?(err)
    end

    # Follow up to max_redirects SAME-ORIGIN redirects (relative, or absolute to the
    # same scheme/host/port), re-issuing a GET. Cross-origin redirects are left as the
    # final 3xx (no implicit off-target sends).
    #
    # `request` is the bytes the payload went out as: a `Location` is a URI-REFERENCE (RFC
    # 7231 §7.1.2), and `next?page=2`, `?page=2` or `../login` resolve against the request
    # that was answered — which is the one fact only the caller holds. Each followed hop then
    # becomes the base for the next, exactly as a browser walks the chain.
    #
    # Answers with how many of them replaced the payload's own response.
    private def follow_redirects(raw : Repeater::Result, request : Bytes) : {Repeater::Result, Int32}
      current = raw
      total_us = raw.duration_us
      base = Gori::Outbound.request_target(request)
      # The bytes that went out (a `$BIND` Host resolved), judged against the template's own.
      authority = request_authority(raw.wire || request, @backend.origin)
      # A keep-alive re-send ANYWHERE in the chain has to reach the row: the collapsed Result
      # below keeps the last hop's fields, so without this an original request that was
      # re-sent and then redirected would report as a single clean send.
      retried = raw.retried?
      # A hop that FAILED — the gate refused its off-scope `Location`, or the target was dead —
      # must NOT overwrite the payload's real answer. The payload's answer is the 3xx we already
      # hold in `current`, and that 302 is exactly what an open-redirect probe is hunting; the
      # old collapse replaced it with the hop's "never dialed" error and destroyed the finding.
      # When a hop errors we keep the last good response and carry the hop's failure as a NOTE on
      # the collapsed error — status and body stay the payload's, since an error and a response
      # are not exclusive (see `cli/run/repeater.cr`). A refused hop is also NOT a payload-block,
      # so it never touches `@blocked`; only `run_one`'s PRIMARY refusal does.
      hop_error : String? = nil
      hops = answered = 0
      while hops < @config.max_redirects
        # A hop is a NEW request, not an in-flight one — same rule as the retry loop in
        # `run_one`: after a stop the payload's own answer (the 3xx in `current`) is the row.
        break if @stopped
        resp = current.response
        break unless resp && (300..399).includes?(resp.status)
        loc = resp.headers.get?("location")
        break unless loc
        nxt, path = redirect_request(loc, base, authority)
        break unless nxt && path
        base = path
        # WHOLE-message verbatim, and not `nil` and not the job's spans. `Sender#send`'s
        # 1-argument overload means "no exclusions", i.e. substitute every `$NAME` an extract
        # rule has bound — and `nxt` is assembled below from a `Location` the ORIGIN chose. A
        # target that reflects a query parameter into `Location` (an ordinary login/redirect
        # endpoint, and precisely what an open-redirect probe aims at) therefore reproduced the
        # operator's payload inside this hop, where the exclusion the first hop got no longer
        # applied: `--payloads '$TOKEN'` put the live session credential in the target's query
        # string and access log while every surface still showed `$TOKEN` and `0 errors`.
        #
        # The job's spans cannot be forwarded — they index the ORIGINAL request's offsets, and
        # the origin may have re-encoded, moved or duplicated the payload on its way through
        # `Location`, so locating them again is guesswork with a credential as the stake.
        # Excluding the whole message needs no guess and gives up nothing: every byte of `nxt`
        # is either a literal gori wrote (`GET`, `Host:`, maybe `Connection: close`) or the origin's
        # own `Location`. Neither is a place an operator could have written a `$NAME` for a
        # binding to resolve, so there is nothing here to substitute in the first place.
        # A hop is a REQUEST, so it owes the operator's rate the same as any other. Only the
        # first request of a payload goes through the dispatch loop's `pace`, so an unpaced
        # chain ran at up to (max_redirects + 1)x the configured rate — 6x at defaults, on
        # every 3xx, which is the ordinary shape of an auth-gated target.
        break unless hop = send_hop(nxt)
        retried ||= hop.retried?
        total_us += hop.duration_us
        hops += 1
        # Keep `current` (the last good response, e.g. the 302) when the hop failed; attach the
        # reason rather than replacing the response with it. Prefixed so no surface reads it as
        # the PAYLOAD's own failure — it is a note about a hop gori chose to follow.
        if err = hop.error
          hop_error = "#{REDIRECT_HOP_REFUSED}#{err}"
          break
        end
        current = hop
        answered = hops
      end
      # Report the whole chain's end-to-end time, not just the final hop's — otherwise a
      # slow original request that 3xx's to a fast resource masks a time-based signal.
      # Named tail, for the reason `Repeater::Result#as_retried` states: `retried` used to sit
      # in the eighth POSITIONAL slot, which `timed_out` had taken in the same round — so every
      # keep-alive re-send in a redirect-following sweep lost its row marker and gained a false
      # `timed_out`. The constructor's tail is keyword-only now, so this cannot recur silently.
      # `wire` is the FIRST hop's: the row is the payload's request, and the bytes the send seam
      # actually wrote for it are what History and a saved run record (`HistoryRecord`).
      return {current, 0} if hops == 0
      {Repeater::Result.new(current.head, current.body, current.response, total_us,
        hop_error || current.error, current.incomplete?,
        delivered: current.delivered?, timed_out: current.timed_out?, retried: retried,
        wire: raw.wire), answered}
    end

    # One hop, sent again while a rate limit holds it (`resend_limited?`): only the hop, for the
    # payload was answered. nil when the run stopped before it left.
    private def send_hop(request : Bytes) : Repeater::Result?
      turn = LimitGate::Turn.new
      limited = nil.as(Repeater::Result?)
      while @limits.enter(turn, slot: true)
        hop = @backend.send(request, Backend.all_verbatim(request))
        return limited || hop if hop.error == CappedBackend::CAP_ERROR
        return hop unless resend_limited?(hop, turn)
        limited = hop
      end
      limited
    end

    # The authority the request ADDRESSED: its own single `Host:` value when it has one gori
    # may write back into a line it authors, else the dial origin's. A template dialled at
    # `10.0.0.5` with `Host: app.internal` is a request to the `app.internal` vhost, so a hop
    # written with `Host: 10.0.0.5` followed `302 Location: /next` to the DEFAULT vhost, and an
    # absolute `Location: http://app.internal/next` was judged cross-origin and not followed.
    #
    # Operator bytes, but they land in a hop gori writes, so `request_token_safe?` (no SP, CTL
    # or DEL: nothing that could end the line) and a parsable authority are required; a
    # duplicated or unsafe `Host:` is a test of its own and the hop falls back to the dial
    # origin. Only `Host` carries over. Cookie / Authorization do not, as before.
    #
    # Only the TEMPLATE's Host, never a payload's: a sweep of the Host header against an origin
    # that reflects it into `Location` must keep that 3xx as the row (it is the finding), not
    # follow it. So the value is honoured only when it equals the baseline template's own, and
    # only as a bare authority — a path, userinfo, query or fragment would leak into the hop.
    private def request_authority(request : Bytes, o : Origin) : String
      dial = Repeater::FlowRequest.authority(o.scheme, o.host, o.port)
      h = single_host(request) || return dial
      return dial unless h == (@template_host ||= single_host(@generator.baseline_request) || "")
      return dial unless Proxy::Codec::Http1.request_token_safe?(h)
      uri = URI.parse("#{o.scheme}://#{h}/") rescue nil
      bare = uri && uri.host.presence && uri.user.nil? && uri.path == "/" && uri.query.nil? && uri.fragment.nil?
      bare ? h : dial
    end

    private def single_host(request : Bytes) : String?
      hosts = Proxy::Codec::Http1.parse_request_head(request).headers.get_all("host")
      hosts.size == 1 ? hosts[0].presence : nil
    end

    # The next hop's request bytes and its request-target, or `{nil, nil}` when the
    # `Location` is not one this run may follow. `base` is the request-target the 3xx answered;
    # `authority` is the one it addressed (`request_authority`), and the hop's `Host:`.
    private def redirect_request(loc : String, base : String, authority : String) : {Bytes?, String?}
      o = @backend.origin
      path = resolve_redirect_path(loc, o, base, authority)
      # The `Location` is chosen by whatever host answered, and the next line splices it
      # straight into a request line — so it gets the same rule as any other remote-chosen
      # request-line token (#397). Checked HERE rather than inside resolve_redirect_path
      # because this is the method that assembles the bytes, and both of that method's
      # branches (relative, and absolute-form same-origin — `URI.parse` keeps a raw space in
      # `path` and `query` just as verbatim) reach the wire through it.
      #
      # Both halves of the rule are live here, not just the SP/TAB one. A bare LF or CR in a
      # field-value survives `parse_headers` (which breaks lines on the two-byte CRLF only),
      # and the response path gates on `framing_ambiguous?` rather than the stricter
      # `obfuscated_header?` — so a `Location` carrying a smuggled request line that does not
      # disturb framing reaches this method and used to put a whole second, attacker-chosen
      # request on the connection. spec/fuzz/redirect_wire_spec.cr pins that off a real socket.
      #
      # An unsafe Location is not followed at all rather than percent-encoded: gori cannot
      # know whether the origin meant a literal space or a broken link, and refusing leaves
      # the run reporting the 3xx it actually got. That matches the existing treatment of a
      # cross-origin Location — the chain stops, the 3xx is the result.
      return {nil, nil} unless path && Proxy::Codec::Http1.request_token_safe?(path)
      # The request's own `Host:`, else `FlowRequest.authority` — the one spelling of a `Host:`
      # value gori writes: an IPv6 literal bracketed (`Host: ::1:8080` is not a host and a port,
      # it is a parse error), the port dropped when it is the scheme default. An absolute
      # Location that names the DIAL address goes to that address's vhost, not the template's.
      host = names_dial?(loc, o) ? Repeater::FlowRequest.authority(o.scheme, o.host, o.port) : authority
      # `Connection: close` is an h1 instruction, and it is only written when nothing pools: on
      # a pooled h1 run it made `ConnPool.reusable_request?` refuse the socket, so every hop
      # dialed a fresh one for a bodyless GET gori wrote itself — no operator bytes to keep.
      # On h2 it is a connection-specific field a conforming server MUST reject (RFC 9113
      # §8.2.2), and it went out on every hop of an h2 sweep. Either way the hop now rides the
      # run's pool like any other request. See `Backend#http2?` / `Backend#pooled?`.
      conn = @backend.field_framed? || @backend.pooled? ? "" : "Connection: close\r\n"
      {"GET #{path} HTTP/1.1\r\nHost: #{host}\r\n#{conn}\r\n".to_slice, path}
    end

    # The same-origin request-target to follow a Location to, or nil for cross-origin /
    # unparsable. `base` is the request-target the 3xx answered, which a RELATIVE reference
    # resolves against (`next`, `?page=2`, `../login` — all legal per RFC 7231 §7.1.2, and all
    # of them used to be dropped on the floor as "unparsable", so the sweep reported the 3xx
    # and the operator read "followed nothing" as "nothing to follow").
    private def resolve_redirect_path(loc : String, o : Origin, base : String, authority : String) : String?
      # `//host/x` is a network-path reference (RFC 3986 §4.2) — it names ANOTHER authority, and
      # is the canonical open-redirect answer. Resolved against the origin's scheme so the
      # same-origin check below decides: a cross-origin authority is dropped like any other,
      # while a same-origin `//host:port/next` is still followed, as this method promises.
      # (`Repeater::Redirect.resolve` prefixes the scheme; the Repeater's follower shares it.)
      # A fragment is never part of a request-target (RFC 9112 §3.2.1); the `resolve` branch
      # below drops it via path + query, so this one must too.
      return loc.partition('#')[0] if loc.starts_with?('/') && !loc.starts_with?("//")
      uri = Repeater::Redirect.resolve(loc, o.scheme, authority, base)
      return nil unless uri && same_origin?(uri, o, authority)
      Repeater::Redirect.request_target_of(uri)
    end

    # Scheme and host are case-insensitive (RFC 3986 §3.1, §3.2.2); `Location: HTTP://Host/`
    # is the same origin. Same origin is the dial origin OR the host the request addressed
    # (`request_authority`) on the DIAL port: the hop dials that one socket address, so a
    # Location on another port is another origin whatever its host.
    private def same_origin?(uri : URI, o : Origin, authority : String) : Bool
      sc = (uri.scheme || o.scheme).downcase
      return false unless sc == o.scheme
      return true if same_authority?(uri, sc, o.host, o.port)
      addressed = URI.parse("#{o.scheme}://#{authority}/") rescue nil
      !!addressed && same_authority?(uri, sc, addressed.host || "", o.port)
    end

    # Whether an absolute (or network-path) `Location` names the dial address itself.
    private def names_dial?(loc : String, o : Origin) : Bool
      return false unless loc.includes?("://") || loc.starts_with?("//")
      uri = URI.parse(loc.starts_with?("//") ? "#{o.scheme}:#{loc}" : loc) rescue nil
      !!uri && same_authority?(uri, o.scheme, o.host, o.port)
    end

    # `uri`'s host and port against `host`/`port`. `parse_target`'s bracket rule for an IPv6
    # literal, in reverse, on both sides. The resolution helpers live in `Repeater::Redirect`,
    # which the Repeater's follower shares.
    private def same_authority?(uri : URI, sc : String, host : String, port : Int32) : Bool
      Repeater::Redirect.same_authority?(uri, sc, host, port)
    end

    private def snapshot : Progress
      # The gRPC framing tally rides along from the Matcher, which is the one object that
      # sees every RENDERED request (see `Matcher#grpc_template?`). All zeroes / nil unless
      # the template was a cleanly-framed gRPC request, so no surface changes for anything else.
      # `@blocked`/`@blocked_reason` are the ENGINE's payload-unit tally (see the field comment),
      # NOT `@backend.blocked` — the backend counts every refused call, which double-counts a
      # gate-refused payload's retries and its redirect hops and poisons `all_blocked`.
      # A budget refusal is the reason named: it is what ended the run (`Fuzz.terminal_verdict`).
      Progress.new(@sent, total, @matched, @errors, @blocked, @backend.budget_refusal || @blocked_reason,
        @backend.sent + @backend.extra_requests,
        @matcher.grpc_stale, @matcher.grpc_requests, @matcher.grpc_stale_reason,
        @backend.ws_notes, @backend.ws_note_reason, @request_macro.try(&.tally),
        @failed, @matcher.limited, @backed_off, @matcher.calibrated_out, @matcher.raw_echoes, @timing.outlier)
    end
  end
end
