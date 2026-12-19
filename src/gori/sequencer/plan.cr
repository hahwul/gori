require "../env"
require "../host_overrides"
require "../outbound"
require "../repeater/flow_request"
require "../fuzz/content_length"
require "../fuzz/engine"
require "./engine"
require "./types"

module Gori::Sequencer
  # Why one option set cannot become a runnable collection.
  #
  # The builder never writes the user-facing sentence: every surface phrases these in its
  # own idiom (`gori run sequence: token location selector is empty` vs the TUI's `set a
  # token location first`), and those strings are part of each surface's contract. So
  # `reason` is the machine-readable fact and the `message` here is only a fallback for a
  # caller that has nothing better to say.
  class PlanError < Exception
    enum Reason
      # Neither an explicit target nor one carried by the seeding flow (live replay).
      NoTarget
      # A target was given but no host could be parsed out of it (`detail` = the
      # Env-expanded string that failed, for surfaces that quote it back).
      BadTarget
      # A token location whose kind needs a selector (cookie / header / regex / jsonpath)
      # was left blank, so every response would miss and the run would only burn requests.
      NoTokenLoc
      # A descriptor that can never extract anything, so every response would miss. Two shapes:
      # a `position` byte range that is empty or reversed (`40:8`), which
      # `TokenExtract.position` answers nil for on EVERY response (`detail` = the range as
      # `A:B`, for surfaces that quote it back); or a regex that does not compile / a jsonpath
      # `JsonPath` refuses (`detail` nil, `message` = `TokenExtract.selector_error`'s sentence).
      BadTokenLoc
      # Manual mode with nothing to analyze: no pasted token, or all of them blank.
      NoTokens
      # The request or the target still names an env var that resolves to nothing, so
      # the run would put the token's own characters on the wire (`detail` = the
      # unresolved tokens, prefixed and comma-joined, for surfaces that quote them back).
      UnresolvedEnv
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
  end

  # A normalized, surface-independent description of ONE sequencer run.
  #
  # Each surface's remaining job is to parse ITS OWN input format into this — `OptionParser`
  # for `gori run sequence`, the JSON args hash for MCP, view state for the TUI tab — and
  # nothing else. Everything downstream of it (Env expansion, origin resolution, the sender,
  # the engine) belongs to `Plan.build`.
  #
  # `config` is the live mutable object the caller owns — the TUI's config overlay binds one
  # `Config` instance and edits it in place, so the plan must read that instance, not a copy.
  # It carries mode / token location / goal / concurrency / rps / throttle / timeout
  # / retries / max_requests / manual tokens / notify policy.
  struct PlanOptions
    # The raw request to replay, BEFORE `Env.expand_wire` — the builder owns the expansion
    # so it happens exactly once (see `Plan.build`). Empty for a manual (analyse-only) run.
    property request : Bytes
    # PROVENANCE: this request is a CAPTURED FLOW's stored bytes, not one the operator typed.
    # Same flag, same meaning and same consequences as `Fuzz::PlanOptions#evidence?` and
    # `Repeater::PlanOptions#evidence?` — with it off, sequencing a capture refused any head
    # carrying an OData/Mongo `$token` and promoted a bare-LF head to CRLF on every replay in
    # the collection, while `gori run repeater <same-flow>` sent it byte-exact.
    # `--request FILE` / stdin / the TUI editor keep the draft behaviour.
    property? evidence : Bool
    # The origin the seeding flow implies, when there is one (nil for --request/stdin).
    property default_target : String?
    # An explicit target, which wins over `default_target` when non-blank.
    property target : String?
    # The effective protocol: the caller has already folded "forced" and "the seeding flow
    # used h2" together, because only the surface knows about its own --http2 flag.
    property? http2 : Bool
    # Send over HTTP/3. Wins over `http2?`; a surface refuses the pair.
    property? http3 : Bool
    # Mode, token descriptor, goal, pacing, caps — the live instance the caller owns.
    property config : Config
    # Verify upstream TLS certificates.
    property? verify : Bool
    # TLS SNI override.
    property sni : String?
    # The project's hostname overrides, or nil when the surface has no project to load them
    # from. Only a surface can reach a Store (or, in the TUI, the live `Session` copy the
    # HOST OVERRIDES pane edits), so this is passed in rather than loaded here.
    property overrides : Gori::HostOverrides?

    def initialize(@request : Bytes = Bytes.empty,
                   *,
                   @evidence : Bool = false,
                   @default_target : String? = nil,
                   @target : String? = nil,
                   @http2 : Bool = false,
                   @http3 : Bool = false,
                   @config : Config = Config.new,
                   @verify : Bool = true,
                   @sni : String? = nil,
                   @overrides : Gori::HostOverrides? = nil)
    end
  end

  # A ready-to-run collection: THE only place a `Sequencer::Engine` is constructed.
  #
  # The sequence *expand → origin → token-descriptor check → sender → engine* used to exist
  # three times over (TUI `SequencerView#build_engine`, `gori run sequence`, MCP
  # `build_sequence_job`), and the copies had drifted: the TUI applied neither `Env.expand`
  # to the replayed request nor the project's host overrides to the dial, so the same
  # request sent from the Sequencer tab and from `gori run sequence` could go to a different
  # machine with different bytes. One builder makes those answers the same by construction.
  #
  # `outbound` is an ARGUMENT, never built here: Layer-1 strictness differs per surface on
  # purpose (`Outbound.agent` / `.cli` / `.interactive`, DESIGN.md §7), and constructing one
  # in here would silently collapse that distinction into whichever policy was hard-coded.
  struct Plan
    getter engine : Engine
    getter config : Config
    # Where every live send is dialled, or NIL on an ANALYSE-ONLY plan. Manual mode reads a
    # pasted token list and never opens a socket, so it has no origin and no sender — where
    # the TUI used to hand the engine a throwaway `Fuzz::Sender` pointed at
    # http://localhost:80 purely to satisfy the constructor.
    getter origin : Fuzz::Origin?
    # The Env-expanded wire bytes the run replays (empty on an analyse-only plan).
    getter request : Bytes
    # The request-target of `request`'s first line, for the surface's Layer-1 scope check
    # (`Outbound#check_request`). Empty on an analyse-only plan — there is no request.
    getter request_target : String
    getter? http2 : Bool
    getter? http3 : Bool

    def initialize(@engine : Engine, @config : Config, @origin : Fuzz::Origin?,
                   @request : Bytes, @request_target : String, @http2 : Bool,
                   @http3 : Bool = false)
    end

    # The progress denominator every surface reports against: the goal in live replay, the
    # non-blank pasted-token count in manual mode.
    def goal : Int32
      @engine.total
    end

    # The origin, for a surface whose options are statically live replay — `gori run
    # sequence` and MCP `sequence_start` both handle their manual path (--tokens /
    # sequence_analyze) without building a plan at all. Raises rather than returning nil so
    # those two need no dead nil-branch around every use.
    def origin! : Fuzz::Origin
      @origin || raise Gori::Error.new("sequencer: an analyse-only plan has no origin")
    end

    def self.build(options : PlanOptions, outbound : Gori::Outbound) : Plan
      config = options.config
      return analyse(config) if config.mode.manual?

      # Origin BEFORE the token descriptor — the order the TUI and `gori run sequence`
      # already reported in. (MCP enforces its own "exactly one of cookie|header|regex|
      # position|jsonpath" rule while parsing the args hash, so a blank descriptor cannot
      # reach the check below from there and its precedence is decided before this point.)
      origin = resolve_origin(options)
      if options.http3? && (why = Repeater::H3Engine.plan_refusal(origin.scheme))
        raise PlanError.new(PlanError::Reason::BadTarget, why, origin.scheme)
      end
      check_token_loc(config.token_loc)

      # ONE `Env.expand_wire` over the request, before anything reads it. The TUI never ran
      # it at all, so a `$TOKEN` in a sequenced request went out literally there while
      # resolving on the other two surfaces; `gori run sequence` and MCP each ran it in
      # their source reader, and doing it there AND here would resolve a var whose value
      # itself contains a `$TOKEN` twice. A DRAFT-time pass, skipped for EVIDENCE — see
      # `PlanOptions#evidence?`.
      #
      # The head-only refusal that used to run first (#519) is gone: a `$NAME` with no value
      # is a literal string on the wire (see `Env::Escape`).
      #
      # `ContentLength.resync_expanded` re-frames the head when expansion moved the BODY's
      # byte length — see its comment. This is the worst place in gori to skip it, because the
      # Sequencer's whole output is a VERDICT about a token: a strict origin 400s the truncated
      # body, no `Set-Cookie` comes back, and the report reads `no usable tokens` — a run spent
      # on a request the origin rejected, reported as if it were about the token. It and the
      # dropped refusal are orthogonal edits to this one statement; the union is what both
      # intended.
      request = if options.evidence?
                  options.request
                else
                  # …except a namespaced `$ENV.X` with no value, refused in a draft (#1666).
                  text = String.new(options.request)
                  if detail = Env.unresolved_env(text)
                    raise PlanError.new(PlanError::Reason::UnresolvedEnv, "unresolved env #{detail}", detail)
                  end
                  Fuzz::ContentLength.resync_expanded(options.request, Env.expand_wire(text))
                end
      # `evidence:` carries the branch above to the SEND seam, where session bindings resolve
      # (`Fuzz::Sender#evidence?`). The Sequencer is the worst place in gori to get this
      # wrong for the same reason the re-framing above gives: its whole output is a
      # VERDICT about a token, and every one of the `--count` samples is the same captured
      # request re-sent. Substituting a `$id` in that capture makes the entropy report a
      # statement about a request the operator never captured — measured at 5 tainted sends
      # out of 6 on `gori run sequence <flow> --bind-from <flow>`.
      # Keep-alive. The Sequencer is the single worst offender in gori for handshakes: every
      # one of `--count` samples (default 500) is the SAME captured request re-sent, to the
      # same origin, at a default concurrency of 1 — so it was paying 500 sequential TCP +
      # TLS handshakes to collect 500 tokens. `idle_conns` is the concurrency because that is
      # the most sockets that can be checked out at once (see `Fuzz::Sender#initialize`).
      #
      # Safe for the verdict this tool produces: `ConnPool` refuses to park a socket whose
      # request or response was not cleanly framed, so a reused connection carries the same
      # bytes a fresh one would. `Engine#orchestrate` closes the backend, which is what
      # releases the parked sockets.
      #
      # h2 is no longer the exception it used to be: since `Repeater::H2Pool` an h2 sequence
      # reuses a connection too (serially — stream 1, then 3, then 5). That is the same
      # trade this knob has always made on HTTP/1.1, not a new one, and it lands on the same
      # escape hatch: an origin whose session issuance is CONNECTION-bound would have its
      # entropy verdict shaped by socket reuse, so `--no-keep-alive` is there to re-take the
      # sample over fresh connections and compare. Worth knowing on h2 specifically, because
      # a sequence seeded from a captured h2 flow selects h2 without being asked.
      sender = Fuzz::Sender.new(origin, outbound, http2: options.http2? && !options.http3?,
        http3: options.http3?, verify: options.verify?,
        sni: resolve_sni(options.sni), timeout: config.timeout, overrides: options.overrides,
        evidence: options.evidence?, keep_alive: config.keep_alive?, idle_conns: config.concurrency)
      engine = Engine.new(request, options.http2? || options.http3?, sender, config)
      outbound.halt = ->engine.stopped?
      new(engine: engine, config: config,
        origin: origin, request: request,
        request_target: Gori::Outbound.request_target(request),
        http2: options.http2? && !options.http3?, http3: options.http3?)
    end

    # Refuse a descriptor that cannot match a response, before a single request is sent.
    #
    # The blank-selector half was always here. The RANGE half was not, and the Sequencer tab's
    # own `position_range` claims it was: `gori run sequence --position 40:8` and MCP's
    # `position: "40:8"` both parse two integers, ask nothing about their order, and start a
    # real collection in which `TokenExtract.position` — whose rule is `nil if hi <= lo` —
    # misses every sample. The run then spends its whole `max_sends` budget and reports
    # `0 usable / N total · no usable tokens`: a report about the ORIGIN'S tokens, produced by a
    # descriptor that never read a byte of them. Only the TUI overlay
    # refused it, and only because it does its own pre-parse.
    #
    # Here rather than in each surface's argument parser, for the reason the builder exists:
    # this is the one seam all three sequence surfaces run through, so they refuse the same
    # descriptors by construction instead of by three copies agreeing.
    #
    # `TokenExtract.position` also clamps both ends to `0..size`, so a negative A is silently
    # read as 0 and any B <= 0 misses every body the same way a reversed range does (#1692).
    private def self.check_token_loc(loc : TokenLoc) : Nil
      if loc.kind.position?
        return if loc.pos_start >= 0 && loc.pos_end > loc.pos_start
        range = "#{loc.pos_start}:#{loc.pos_end}"
        raise PlanError.new(PlanError::Reason::BadTokenLoc,
          "token byte range #{range} is empty", range)
      end
      if loc.selector.strip.empty?
        raise PlanError.new(PlanError::Reason::NoTokenLoc, "no token location selector")
      end
      # A regex that does not compile or a jsonpath that does not parse used to pass here and
      # fail only after start: the regex at the engine's compile, the jsonpath by missing every
      # sample and spending the whole budget.
      return unless bad = TokenExtract.selector_error(loc.kind, loc.selector)
      raise PlanError.new(PlanError::Reason::BadTokenLoc, bad)
    end

    # A manual run: the pasted tokens are replayed into the same event stream with no
    # sender, no origin and no request — nothing here can reach the network.
    private def self.analyse(config : Config) : Plan
      if config.manual_tokens.all?(&.empty?)
        raise PlanError.new(PlanError::Reason::NoTokens, "no tokens to analyze")
      end
      new(engine: Engine.new(Bytes.empty, false, nil, config), config: config,
        origin: nil, request: Bytes.empty, request_target: "", http2: false)
    end

    # The SNI override expanded as the Repeater plan expands it (`FlowRequest.dial_sni`).
    private def self.resolve_sni(raw : String?) : String?
      Repeater::FlowRequest.dial_sni(raw)
    rescue e : Repeater::FlowRequest::DialTargetError
      raise PlanError.new(PlanError::Reason::UnresolvedEnv, e.message.to_s, e.detail)
    end

    # The explicit target when it has one, else the seeding flow's. Blank counts as absent
    # (an agent that sends `"url": ""` means "use the flow's", not "fail").
    #
    # The REQUEST half deliberately does NOT refuse an unresolved token — see `build`: a `$NAME`
    # with no value is a literal string on the wire (`Env::Escape`), which a request may
    # legitimately carry. The manual (analyse-only) path returns before this and needs none.
    private def self.resolve_origin(options : PlanOptions) : Fuzz::Origin
      raw = options.target.presence || options.default_target.presence
      raise PlanError.new(PlanError::Reason::NoTarget, "no target origin") unless raw
      Fuzz::Origin.dial(raw)
    rescue e : Repeater::FlowRequest::DialTargetError
      raise PlanError.new(e.unresolved? ? PlanError::Reason::UnresolvedEnv : PlanError::Reason::BadTarget, e.message.to_s, e.detail)
    end
  end
end
