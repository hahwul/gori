require "../decoder"
require "../env"
require "../host_overrides"
require "../outbound"
require "../repeater/flow_request"
require "../request_macro"
require "./content_length"
require "./engine"
require "./generator"
require "./grpc_fields"
require "./matcher"
require "./payload"
require "./template"
require "./types"

module Gori::Fuzz
  # Why one option set cannot become a runnable plan.
  #
  # The builder never writes the user-facing sentence: every surface phrases these in its
  # own idiom (`gori run fuzz: no positions — add §…§ markers, --auto, or --mark TOKEN`
  # vs the TUI's `mark a position first — ^A params · ^K word`), and those strings are
  # part of each surface's contract. So `reason` is the machine-readable fact and the
  # `message` here is only a fallback for a caller that has nothing better to say.
  class PlanError < Exception
    enum Reason
      # The template carries no §…§ position after auto-marking and --mark tokens.
      NoPositions
      # Neither an explicit target nor one carried by the seeding flow.
      NoTarget
      # A target was given but no host could be parsed out of it (`detail` = the
      # Env-expanded string that failed, for surfaces that quote it back).
      BadTarget
      # No payload sets at all.
      NoPayloads
      # The template or the target still names an env var that resolves to nothing, so
      # the run would put the token's own characters on the wire (`detail` = the
      # unresolved tokens, prefixed and comma-joined, for surfaces that quote them back).
      UnresolvedEnv
      # `--race`/`race_count` below 2 — a race needs at least two connections in flight
      # together, so 1 is just a send (refused, not silently clamped, so the operator sees why).
      # Also a race group that would send more than `max_requests` (`detail` = the request
      # count the group needs, warm-ups included; nil for the below-2 case): a group is sent
      # whole, so the cap can only be honoured by refusing it (#1204).
      BadRaceCount
      # The run's TLS fingerprint override names a preset gori does not have (`detail` = the
      # name as given). Refused rather than ignored, for the reason `Repeater::PlanError`'s
      # twin gives: an unknown name applies NOTHING, so the whole sweep would go out with
      # gori's bare hello while the result set claimed a browser's.
      TlsPreset
    end

    getter reason : Reason
    getter detail : String?
    # `NoPositions` because a `--param` / `params` name is in no query, cookie or body field:
    # those names, so each surface can say so in its own flag's words.
    getter missing_params : Array(String)?

    def initialize(@reason : Reason, message : String, @detail : String? = nil,
                   @missing_params : Array(String)? = nil)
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

  # A `§value¦chain§` marker names a converter this run cannot apply: an unknown token, or a
  # saved chain gori ITSELF registered as unusable (recursive, or past `Library::MAX_TOKENS`).
  # Either way the payload would go out un-transformed, which is the one outcome a marked
  # position must never produce silently.
  #
  # Deliberately NOT a `PlanError`. That enum is the machine-readable FACT behind a sentence
  # each surface writes in its own idiom, naming its own controls (`--mark TOKEN` vs `^A
  # params · ^K word`) — and this refusal has no surface idiom to write. The chain lives in
  # settings.json, all four surfaces resolve it through the same `Decoder.shared_registry`, and
  # the remedy (`gori run decoder list`, or the Decoder tab) is word-for-word the same
  # everywhere. So the builder writes the sentence once and every surface's EXISTING
  # `Gori::Error` path carries it unchanged: `gori run fuzz` aborts with it (`CLI.run`'s
  # `rescue ex : Error`, cli.cr), MCP
  # codes it `INVALID_ARGUMENT` with the message intact (mcp/tools.cr:1644), the Fuzzer tab
  # shows it in place of the run. That also keeps the change inside the fuzz boundary — a new
  # `PlanError::Reason` member breaks the exhaustive `case … in` in six files outside it.
  class ChainError < Gori::Error
    # The ONE envelope every `§…§ chain cannot run` refusal raises — the template-level guard
    # (`Plan.refuse_unrunnable_chains`, and its Repeater twin, now the same call), the per-value
    # guard (`RepeaterView#refuse_failed_chains`), and the WS/gRPC plan preflights. `bad` is the
    # list of reasons; deduped and joined here so a refusal listing several kinds reads as one
    # sentence and that sentence has a single author (§2.1: it lives in `fuzz/`).
    def self.unrunnable(bad : Array(String)) : ChainError
      new("§…§ chain cannot run: #{bad.uniq.join("; ")}. " \
          "The payload would go out untransformed — fix or remove the chain " \
          "(list the converters with `gori run decoder list`)")
    end
  end

  # A WebSocket run asked for something only an HTTP sweep has, or handed frames to a template
  # that has no handshake to ride them.
  #
  # Deliberately NOT a `PlanError::Reason`. That enum is the machine-readable fact behind a
  # sentence each surface writes in its own idiom, and AGENTS.md lists adding a member to it as
  # a trap: three surfaces `case … in` it exhaustively, and one of them is the TUI Fuzzer tab,
  # which has no WebSocket path at all and so can never produce this refusal — a new member
  # would drag it into the diff to handle a case it cannot reach. Same shape and the same
  # argument as `ChainError` directly above: these refusals have no surface idiom to write
  # (`--race is HTTP-only` reads identically on the CLI and on MCP), so the builder writes the
  # sentence once and every surface's existing `Gori::Error` path carries it unchanged.
  class WsError < Gori::Error
  end

  # A normalized, surface-independent description of ONE fuzz run.
  #
  # Each surface's remaining job is to parse ITS OWN input format into this — `OptionParser`
  # for `gori run fuzz`, the JSON args hash for MCP, view state for the TUI tab — and nothing
  # else. Everything downstream of it (marking, template parse, payload sets, generator,
  # sender, engine, and the `Env.expand` / host-override / decoder-registry wiring that used
  # to drift between the three copies) belongs to `Plan.build`.
  #
  # `config` and `matcher` are the live mutable objects the caller owns. The TUI's cards edit
  # its `Config` and `Matcher` in place while a tab is open, so the caller hands over that
  # instance (a copy taken earlier would miss the latest edit). `Plan.build` then takes its own
  # `snapshot` at build time: the run sweeps what was confirmed, and an edit made while it runs
  # reaches only the next build.
  struct PlanOptions
    # Raw template text, BEFORE `Env.expand` — the builder owns the expansion so it happens
    # exactly once (see `Plan.build`).
    property template : String
    # PROVENANCE: this template is a CAPTURED FLOW's stored bytes, not a request the operator
    # typed or edited. Identical in meaning and consequence to `Repeater::PlanOptions#evidence?`,
    # and it exists for the same reason that one does: "send this capture to the fuzzer" is
    # the main consumer of a captured flow, and the draft-time passes the replay path stopped
    # running were still running here. Concretely, with it OFF a capture was
    #
    #   * REFUSED outright when its head carried a `$` nobody typed — OData `$filter`/`$top`,
    #     Mongo `$where`, an `$IFS` shell probe, `$user.name` SSTI — and the refusal's own
    #     remedy ("set the variable") would have SUBSTITUTED a value and swept a different
    #     request; and
    #   * silently un-desynced when its head was bare-LF terminated, because `expand_wire`
    #     re-terminates a head with CRLF. `gori run repeater 3` replays that capture
    #     byte-exact; `gori run fuzz 3` promoted it and reported a clean run.
    #
    # A `--request FILE` / stdin / TUI-editor template keeps the draft behaviour: those bytes
    # ARE a draft, the editor's fresh lines really do end in LF, and a `$KEY` there is a
    # variable reference the operator meant.
    property? evidence : Bool
    # LITERALNESS: send the template the operator wrote AS WRITTEN — `gori run fuzz
    # --verbatim`, MCP `fuzz_start{verbatim:true}`. The Repeater's `--verbatim` by the same
    # name and the same meaning (`Repeater::PlanOptions#expand_request?`/`#expand_bindings?`):
    # no `Env.expand_wire` (so a bare-LF head stays bare-LF and `$ENV`/`$GEN`/`$$` stay the
    # literal bytes), no session-binding pass and no client hints at the send seam
    # (`Sender#expand_bindings?`), no h2/h3 field-name lowercasing. The `§…§` splice is the only
    # change a payload makes.
    #
    # A separate word from `evidence?` because it is not provenance: the template is the
    # operator's draft. It switches `Config#update_content_length?` off (`Plan.build`, before
    # anything reads it): a `--verbatim` that re-framed the body would not be one.
    property? verbatim : Bool
    # The origin the seeding flow implies, when there is one (nil for --request/stdin).
    property default_target : String?
    # An explicit target, which wins over `default_target` when non-blank.
    property target : String?
    # Mark every query / cookie / body parameter value (`--auto`, MCP `auto:true`).
    property? auto_mark : Bool
    # Literal tokens to wrap in §…§ (`--mark`, MCP `marks`). Applied after `auto_mark`.
    property marks : Array(String)
    # Parameter names whose values to mark (`--param`, MCP `params`): `auto_mark` narrowed to
    # these query / cookie / body fields. Empty = no narrowing.
    property params : Array(String)
    # The effective protocol: the caller has already folded "forced" and "the seeding flow
    # used h2" together, because only the surface knows about its own --http2 flag.
    property? http2 : Bool
    # Send over HTTP/3. Wins over `http2?`; a surface refuses the pair.
    property? http3 : Bool
    # Payload sources, in position order. `Plan.build` pairs each with `processors`.
    property sources : Array(PayloadSource)
    # The processing pipeline applied to EVERY set — one list, shared by every set rather than
    # declared per set.
    #
    # Set by `gori run fuzz` (`--prefix/--suffix/--encode/--case/--hash/--regex-replace`) and by
    # MCP `fuzz_start{processors}`. NOT by the TUI: `FuzzerView#build_engine` passes none and the
    # Fuzzer tab has never had a processor UI (`Fuzz::Processor` appears nowhere under
    # `src/gori/tui/`). This comment used to claim "all three surfaces share one list", which was
    # false in the commit that wrote it — the same #366 change added the CLI/MCP wiring and
    # touched `tui/fuzzer_view.cr` without wiring it. Recorded rather than quietly widened, per
    # DESIGN.md's preamble; closing it is a TUI feature, not a rewording.
    property processors : Array(Processor)
    # Percent-encode a payload spliced into a QUERY-STRING or FORM-BODY position (the
    # default). `false` is the operator's escape hatch — `gori run fuzz --no-encode`, MCP
    # `no_encode:true` — for a run whose payload IS the raw byte. See `Fuzz::AutoEncode`
    # for what the default covers, what it deliberately leaves raw, and why an explicit
    # `processors` pipeline or a per-position `¦chain` already turns it off on its own.
    property? auto_encode : Bool
    # Mode / concurrency / rps / throttle / retries / timeout / follow_redirects /
    # auto_calibrate / keep_bodies (the evidence policy) / max_requests.
    property config : Config
    # Match + filter conditions and the extract regex.
    property matcher : Matcher
    # Verify upstream TLS certificates.
    property? verify : Bool
    # TLS SNI override.
    property sni : String?
    # The project's hostname overrides, or nil when the surface has no project to load
    # them from. Only a surface can reach a Store, so this is passed in rather than loaded.
    property overrides : Gori::HostOverrides?
    # The `$KEY` table an EVIDENCE template may substitute from, or nil for "none" — the
    # historical evidence behaviour and still the default for every surface that cannot tell
    # a captured token from a typed one (`gori run fuzz --evidence`, MCP).
    #
    # A surface WITH an editor can tell: `FuzzerView` records the names its capture arrived
    # with and passes everything else, so a `$TOKEN` the operator adds to a seeded template
    # substitutes while the capture's own `$filter` stays the origin byte it is. Ignored
    # unless `evidence?` — a draft expands the full table and always has.
    property env_vars : Hash(String, String)?
    # `env_vars`' counterpart for the names the SEND seam resolves (`$BIND`, `$GEN`): the capture's
    # own, which stay literal while the operator's resolve (`Sender#evidence_literals`). nil keeps
    # every one of them literal. Ignored unless `evidence?`.
    property evidence_literals : Set(String)?
    # Schema-known gRPC fields to sweep, as the operator NAMED them: `role`, `profile.age`,
    # `tags[1]`, a bare field number, each optionally carrying `¦chain`. Resolved against the
    # seed message by `Fuzz::GrpcFieldTemplate.build`, which is also where every refusal lives.
    #
    # A NAME rather than a byte range, because the wire encoding of a value is not a thing an
    # operator can usefully wrap `§…§` around: marking an `int32` means marking the octets of a
    # varint, and `-3` is a different set of octets as `int32`, `sint32`, `bool` or an enum.
    # These positions follow the template's own `§…§` positions in the run's index space, so
    # `--mode`, the payload sets and `--mark` all keep their meaning (see `GrpcFieldTemplate`).
    property grpc_fields : Array(String)
    # The outbound WebSocket frame script, or nil for an ordinary HTTP sweep.
    #
    # NON-NIL AND NON-EMPTY is the "this is a WebSocket run" bit — there is no separate boolean,
    # so the two cannot disagree. An EMPTY array folds to an ordinary HTTP sweep rather than to
    # a handshake-only framed run: see `build_ws_script`, which is where that is decided for
    # every surface at once.
    #
    # `template` still carries the handshake, which is why nothing else here needed a WS
    # spelling: the handshake is part 0 of the run's position space (see `Fuzz::WsScript`), so
    # `auto_mark`, `marks`, `sources`, `processors` and `auto_encode` all keep their meaning.
    property ws_messages : Array(WsMessageSource)?
    # The project a `ProjectSource` in `sources` reads (#1352), or nil when the surface has no
    # project to read. Passed in rather than loaded, like `overrides`: only a surface can reach a
    # store. `Plan.build` resolves every `ProjectSource` against it — the one place a project is
    # read for a run — and a source with no project to read is refused there, by name.
    property project : Gori::Store?
    # Whether a `¦chain` may run an `exec:` step (false: MCP's `exec` denied, see
    # `MCP::Tools#exec_refusal`). Checked before the seed rendering, which already runs a chain.
    property? commands_allowed : Bool
    # Whether a `¦chain`'s `exec:` step may run while the plan is BUILT. False for a build that
    # only validates and is never run (`PreparedSession`): the baseline render the builder reads
    # for the gRPC and Content-Length checks replays every chain, and preparing a tab sends
    # nothing, so it must not fork the operator's command either. A run keeps the default.
    property? run_hooks : Bool

    def initialize(@template : String = "",
                   *,
                   @evidence : Bool = false,
                   @verbatim : Bool = false,
                   @default_target : String? = nil,
                   @target : String? = nil,
                   @auto_mark : Bool = false,
                   @marks : Array(String) = [] of String,
                   @params : Array(String) = [] of String,
                   @http2 : Bool = false,
                   @http3 : Bool = false,
                   @sources : Array(PayloadSource) = [] of PayloadSource,
                   @processors : Array(Processor) = [] of Processor,
                   @auto_encode : Bool = true,
                   @config : Config = Config.new,
                   @matcher : Matcher = Matcher.new,
                   @verify : Bool = true,
                   @sni : String? = nil,
                   @overrides : Gori::HostOverrides? = nil,
                   @env_vars : Hash(String, String)? = nil,
                   @evidence_literals : Set(String)? = nil,
                   @grpc_fields : Array(String) = [] of String,
                   @ws_messages : Array(WsMessageSource)? = nil,
                   @project : Gori::Store? = nil,
                   @commands_allowed : Bool = true,
                   @run_hooks : Bool = true)
    end

    # The options a run owns: the caller's mutable objects copied, so that nothing the form
    # edits after `Plan.build` reaches the engine, generator or matcher. The `Config` is
    # what `Generator`/`Engine` read per request, and a TUI Mode change during calibration
    # turned a confirmed sniper run into a cluster bomb. The arrays are copied too, because
    # `PayloadSet` keeps `processors` and the generator draws from `sources`. Left shared on
    # purpose: `overrides` (the session's live, mutex-guarded routing table, which the proxy
    # reads too) and `project` (a store).
    def snapshot : PlanOptions
      copy = self
      copy.config = config.snapshot
      copy.matcher = matcher.snapshot
      copy.marks = marks.dup
      copy.params = params.dup
      copy.sources = sources.dup
      copy.processors = processors.dup
      copy.grpc_fields = grpc_fields.dup
      copy.ws_messages = ws_messages.try(&.dup)
      copy.env_vars = env_vars.try(&.dup)
      copy
    end
  end

  # `Plan.build`'s refusal of a chain step that runs a local command: under
  # `commands_allowed? == false`, or (`from_env?`) on any surface when an env value supplied
  # that step (`Plan.env_splice_refusal`). Not a `PlanError::Reason`. A `Gori::Error`, so
  # the TUI and `gori run fuzz` print the message as they print every other builder refusal.
  class CommandsRefused < Gori::Error
    getter? from_env : Bool
    # The chains that run one, for a surface that asks its operator about them.
    getter commands : String?

    def initialize(message : String, @from_env : Bool = false, @commands : String? = nil)
      super(message)
    end
  end

  # A ready-to-run fuzz job: THE only place a `Fuzz::Engine` is constructed.
  #
  # The sequence *expand → auto-mark → mark → template parse → origin → payload sets →
  # generator → sender → engine* used to exist three times over (TUI `build_engine`,
  # `gori run fuzz`, MCP `build_fuzz_job`), and the copies had drifted: the TUI never
  # applied the project's host overrides, and `gori run fuzz` ran `Env.expand` over a
  # flow's target TWICE (once on the raw target, again inside `resolve_fuzz_target`), so
  # a var whose value itself contained a `$TOKEN` expanded on one surface but not another.
  # One builder makes those answers the same by construction.
  #
  # `outbound` is an ARGUMENT, never built here: Layer-1 strictness differs per surface on
  # purpose (`Outbound.agent` / `.cli` / `.interactive`, DESIGN.md §7), and constructing one
  # in here would silently collapse that distinction into whichever policy was hard-coded.
  struct Plan
    getter engine : Engine
    getter generator : Generator
    getter matcher : Matcher
    getter config : Config
    getter origin : Origin
    getter template : Template
    getter? http2 : Bool
    getter? http3 : Bool
    # The run's keep-alive pool, or nil when it runs connection-per-send (`keep_alive` off,
    # or a WebSocket run). `Repeater::Pool` — `ConnPool` on HTTP/1.1, `H2Pool` on h2 — because
    # a surface reads only the counters, which mean the same on both. They report how many
    # handshakes the run actually paid for: the one directly observable measure of what
    # pooling bought.
    getter pool : Pool?
    # The request-target of the template's first line, taken BEFORE marking so the §…§
    # bytes never leak into the string the scope gate matches on.
    getter request_target : String
    # {token, occurrence count} per `--mark`, in the order the marks were applied — the
    # CLI warns when one token silently matched several spots (including in headers).
    getter mark_matches : Array({String, Int32})
    # The `--mark` / MCP `marks` tokens that DID occur but made no position, because every
    # occurrence was already inside a `§…§` region — or flush against one — that `--auto` or an
    # earlier `--mark` had made. `wrap_token` must skip those (see the harm it enumerates) but
    # a skip is indistinguishable from `{token, 0}` for a token that is simply not in the
    # text, and neither the CLI's `occ > 1` note nor the `NoPositions` refusal (auto_mark's
    # positions exist) says anything. So the operator's explicit mark silently did nothing.
    # Reported here for the same reason `rewrites_content_length?` is: a fact about the run
    # that only the builder can see, said ONCE, up front, by whichever surface asked.
    getter shadowed_marks : Array(String)

    # The marks that do not occur in the request at all: `{token, 0}` minus `shadowed_marks`.
    def missing_marks : Array(String)
      mark_matches.compact_map { |(tok, n)| tok if n.zero? && !shadowed_marks.includes?(tok) }
    end

    # The marks that also land on the request's framing (its HTTP version, its Host header),
    # and where: a value sweep there corrupts the request rather than testing a parameter.
    def mark_framing_hits : Hash(String, Array(String))
      base = String.new(generator.baseline_raw)
      mark_matches.each_with_object({} of String => Array(String)) do |(tok, n), hits|
        next if n.zero?
        where = Template.framing_hits(base, tok)
        hits[tok] = where unless where.empty?
      end
    end

    # How many payload sets this run was given but will never draw from — the count, not the
    # sets, because the operator identifies them by the ORDER they typed them in.
    #
    # `Generator`'s set contract is silent by construction: Sniper and BatteringRam read
    # `@sets[0]` and nothing else, and Pitchfork / ClusterBomb map set `k` to position `k`, so
    # any set past position_count is never opened. Both discards happened with no word said —
    # `-w users.txt -w passwords.txt` under the DEFAULT mode swept `users.txt` into both
    # positions and reported `N sent · 0 errors`, a run that looks like the one the operator
    # asked for and tested half of it. A missing wordlist in the dropped slot did not even
    # raise, because nothing ever opened it.
    #
    # A NOTE and not a refusal, for the reason `ws_ignored_knobs` gives: passing more sets than
    # a mode consumes is not wrong (a saved command line switched from pitchfork to sniper for
    # one run is the ordinary case), it is just inert — and being told nothing is how the
    # operator comes to believe both lists were swept.
    getter unused_payload_sets : Int32
    # The opposite case, as a sentence both `gori run fuzz` and MCP print: Pitchfork /
    # ClusterBomb given FEWER sets than positions hand each extra position set 1
    # (`Generator#set_for`). Intended, but as silent as the surplus above, and it multiplies a
    # cluster-bomb's request count. nil when every position has a set of its own (#1704).
    getter reused_set_note : String?
    # Which positions this run percent-encodes for, and the encode itself. Exposed so a
    # surface can SAY so (the CLI notes it once, up front, and names `--no-encode`) and so
    # the TUI's request RECONSTRUCTION can reproduce the bytes the generator produced —
    # `AutoEncode.none` when an explicit `--encode`, `--no-encode`, or a
    # template with no query/form position turned it off.
    getter auto_encode : AutoEncode
    # The `update_content_length` pass will REWRITE a Content-Length the operator authored —
    # i.e. the template's declared CL already disagrees with its own body BEFORE any payload
    # is substituted, which only happens on purpose. Computed here rather than discovered per
    # request so a surface can say it ONCE, up front, and name the flag that turns it off.
    # False when the knob is already off, or when the declared length was correct anyway.
    getter? rewrites_content_length : Bool
    # The template carries a body that NOTHING will frame: it declares no `Content-Length` and
    # no chunked `Transfer-Encoding`, and this run will not add one either (`--verbatim` / the
    # Auto Content-Length toggle is off). An HTTP/1.1 origin reads a request with no framing
    # header as having a ZERO-LENGTH body — a request body has no close-delimited form — so
    # every payload spliced into that body is scored against a request the origin never read it
    # from, and the run reports statuses for a test it did not run.
    #
    # A NOTE and not a refusal, for the reason `ws_ignored_knobs` gives: an unframed request is
    # a legitimate thing to send on purpose, and refusing a run over it would be hostile. What
    # is not legitimate is sending it by accident and being told nothing, which is what happened
    # while `update_content_length` stopped short of adding the header (see there). The remedy this one
    # names is the OPPOSITE of `rewrites_content_length?`'s: turn the knob ON, not off.
    getter? unframed_body : Bool
    # A position inside a chunk of a chunked body, as a sentence every surface prints. The chunk
    # sizes go out as written, so a payload of another length breaks the framing and its row
    # tells how the target reads that, not what it makes of the payload. Nil for any other run.
    getter chunked_note : String?
    # The marked WebSocket script, or nil for an ordinary HTTP sweep. `template` above stays the
    # HANDSHAKE template in either case — it is part 0 of the script's position space — so a
    # surface reading `plan.template` keeps its type and its meaning.
    getter ws_script : WsScript?
    # Config knobs this run cannot honour because it is a WebSocket sweep.
    #
    # SYMBOLS, not sentences: each surface names its own control (`--follow-redirects` on the
    # CLI, `follow_redirects` on MCP), which is the same division of labour `PlanError::Reason`
    # exists for. A fact about the run that only the builder can see, said ONCE, up front — the
    # contract `shadowed_marks` and `rewrites_content_length?` already have.
    #
    # These are IGNORED, not refused, and the distinction is deliberate. `--follow-redirects`
    # names a hop a 101-or-error exchange cannot produce, `--timeout` names a per-operation
    # bound `WsEngine` does not take (it paces on `--idle-ms`), and `--ac` would open a full
    # session per calibration sample. All three are inert rather than wrong, and refusing a
    # whole run over an inert flag is hostile — while staying silent about it is how an operator
    # comes to believe a sweep followed redirects it never followed.
    getter ws_ignored_knobs : Array(Symbol)
    # The resolved schema-known gRPC field positions, or nil when the run named none.
    # `template` above stays the request's own `Template` in either case — it is part 0 of this
    # composite's position space — so a surface reading `plan.template` keeps its type and its
    # meaning, exactly as it does for `ws_script`.
    getter grpc_fields : GrpcFieldTemplate?

    # The VALIDATED per-run TLS fingerprint override (#844), or nil. Carried on the plan so a
    # surface can say which handshake produced this run's results without re-deriving it from
    # `config` — `config.tls_preset` is what the operator typed, this is what the dial uses.
    getter tls_preset : String?

    # What each project-derived payload set (`ProjectSource`, #1352) read: its source, how many
    # flows and values, what was withheld as sensitive, and what cut it short — in the order the
    # sets were given. Empty for a run with none. A fact about the run only the builder can see,
    # said once up front by whichever surface asked, and never carrying a value.
    getter payload_reports : Array(PayloadFrom::Report)

    # The run's request-time macro (#1350), or nil when it has none. The same object the engine
    # gates every candidate through; a surface reads `request_macro_info` for the plan-time line
    # and `Progress#request_macro` for what happened.
    getter request_macro : RequestMacro::Lane?

    def initialize(@engine : Engine, @generator : Generator, @matcher : Matcher,
                   @config : Config, @origin : Origin, @template : Template,
                   @http2 : Bool, @request_target : String,
                   @mark_matches : Array({String, Int32}), @pool : Pool? = nil,
                   @rewrites_content_length : Bool = false,
                   @unframed_body : Bool = false,
                   @chunked_note : String? = nil,
                   @shadowed_marks : Array(String) = [] of String,
                   @unused_payload_sets : Int32 = 0,
                   @reused_set_note : String? = nil,
                   @auto_encode : AutoEncode = AutoEncode.none,
                   @ws_script : WsScript? = nil,
                   @ws_ignored_knobs : Array(Symbol) = [] of Symbol,
                   @grpc_fields : GrpcFieldTemplate? = nil,
                   @tls_preset : String? = nil,
                   @payload_reports : Array(PayloadFrom::Report) = [] of PayloadFrom::Report,
                   @request_macro : RequestMacro::Lane? = nil,
                   @http3 : Bool = false)
    end

    # What the macro does to this run, said before it starts: the steps, the cadence, whether a
    # value is shared between candidates, and the parallelism that leaves the run. nil without a
    # macro. The engine's OWN clamped concurrency and race size, so the line cannot describe a
    # number the run will not use.
    def request_macro_info : RequestMacro::Info?
      @request_macro.try(&.info(@engine.concurrency, @engine.race_count, @engine.grouped?))
    end

    # Does this run sweep a WebSocket script rather than an HTTP request?
    def websocket? : Bool
      !@ws_script.nil?
    end

    # The run's TOTAL positions, across every part. `template.position_count` is the
    # handshake's alone on a WS run, and the request's `§…§` alone on a gRPC field run, so a
    # surface that reports "N positions" must ask this.
    def position_count : Int32
      if ws = @ws_script
        ws.position_count
      elsif grpc = @grpc_fields
        grpc.position_count
      else
        @template.position_count
      end
    end

    # Candidate request count, or nil when unknown / Int64-overflowing. Reads the payload
    # sets (a wordlist is counted + opened here), so a bad path surfaces as `Gori::Error`
    # at this call, not from inside a worker fiber.
    def total : Int64?
      @engine.total
    end

    def self.build(options : PlanOptions, outbound : Gori::Outbound) : Plan
      # FIRST, before anything reads or writes them: the run owns its config and matcher (see
      # `PlanOptions#snapshot`). The `--verbatim` write below and the matcher syncs further down
      # land on this copy, not the caller's. `Plan#config` / `#matcher` are what the run used.
      options = options.snapshot
      options.config.update_content_length = false if options.verbatim?
      # ONE `Env.expand_wire` over the template, before anything reads it.
      #
      # There USED to be a refusal in front of it, when a token in the HEAD resolved to
      # nothing (#519). It is gone: a `$NAME` with no value is a literal string on the wire
      # (see `Env::Escape`), and this check refused a GraphQL query string, a Mongo `$where`
      # filter and a JSON Schema `$ref` in a header — all of them the operator's test case.
      # `$$` is the escape for a name that DOES resolve.
      #
      # `expand_wire`, not `expand`: this was the ONE plan builder of the three that skipped
      # the head's LF→CRLF promotion (`miner/plan.cr` and `sequencer/plan.cr` have always
      # used it), and the TUI editor joins lines with LF. So every Fuzzer run launched from
      # the TUI put a BARE-LF request head on the wire while the Repeater, on the same flow
      # in the same session, sent CRLF. A bare LF is itself a front-end/back-end desync
      # primitive, so it does not merely look untidy — it confounds every result the sweep
      # produces. The body is left byte-exact either way; `expand_wire` only touches the head.
      #
      # BOTH steps are skipped for EVIDENCE (`PlanOptions#evidence?`): a captured head's `$`
      # was not typed by anyone, and its terminators are already exact wire bytes. The
      # marking, template parse and payload splice below are unchanged either way — a
      # position is a position whether the operator marked it in an editor or `--auto`
      # found it in a capture.
      #
      # `env_vars` narrows the first step rather than cancelling it: a surface that knows
      # WHICH names the capture brought (the TUI template editor) hands over the rest, so an
      # operator-typed `$TOKEN` in a seeded template expands and the capture's `$filter` does
      # not. nil — every other evidence caller — keeps the blanket skip.
      # The plain pass the splice rode on, for `refuse_env_splice` to expand one raw fragment with.
      fragment = ->(frag : String) { Env.expand(frag) }
      text =
        if options.evidence?
          # `unescape: Owns::None`: `Escape::Preserve` is a BARE-mode knob, and under the namespaced
          # grammar `Env.unescape_set` ignores it and hands this pass its own `resolve` set — so a
          # narrowed evidence expansion CONSUMED `$$ENV.X` and replayed `$ENV.X`. The narrowing is
          # about the var TABLE; the escape belongs to the capture either way.
          # Evidence framing is already wire data; an editor owns any newline promotion.
          # A name typed into it is refused without a value as in a draft, where the capture's are known.
          if (literals = options.evidence_literals) && (detail = Env.unresolved_env(options.template, literals))
            raise PlanError.new(PlanError::Reason::UnresolvedEnv, "unresolved env #{detail}", detail)
          end
          if vars = options.env_vars
            fragment = ->(frag : String) { Env.expand(frag, vars, unescape: Env::Owns::None) }
            Env.expand(options.template, vars, unescape: Env::Owns::None,
              splice: Template.literal_splice(options.template))
          else
            options.template
          end
        elsif options.verbatim?
          # `PlanOptions#verbatim?`: the operator's bytes, no pass at all — and so no
          # unresolved-env refusal either, as for the Repeater's `--verbatim`.
          options.template
        else
          # …except a namespaced `$ENV.X` with no value, refused in a draft (#1666).
          if detail = Env.unresolved_env(options.template)
            raise PlanError.new(PlanError::Reason::UnresolvedEnv, "unresolved env #{detail}", detail)
          end
          # Each value is spliced as a LITERAL (`Template.literal_splice`): a project value is
          # data, and the `§…§` parse below must not read a position or a `¦chain` out of it.
          String.new(Env.expand_wire(options.template, splice: Template.literal_splice(options.template)))
        end
      # The expanded parse must match the raw one, and an env value may supply a chain step's
      # argument, never the command step itself (`env_splice_refusal`).
      refuse_env_splice(options.template, text, fragment)
      # The FRAME payloads, expanded on the same provenance axis as the head one line up: a
      # frame the operator typed (`--message`, MCP `messages`) resolves its `$KEY`, a CAPTURED
      # frame does not. `Env.expand`, not `expand_wire` — a frame has no head, so there is no
      # LF→CRLF promotion to make and nothing in it is a message boundary.
      # A typed frame takes the head's #1666 refusal too. A BINARY frame takes no `$ENV` pass, as
      # on the Repeater's frame paths (`send_websocket`, `gori run repeater send`, the TUI); the send
      # seam's binding pass is a separate step and still sees it.
      ws_texts = options.ws_messages.try(&.map do |m|
        next m.payload if m.evidence || options.verbatim? || m.opcode != Proxy::WS::OP_TEXT.to_i
        if detail = Env.unresolved_env(m.payload)
          raise PlanError.new(PlanError::Reason::UnresolvedEnv, "unresolved env #{detail}", detail)
        end
        Env.expand(m.payload, splice: Template.literal_splice(m.payload)).tap do |frame|
          refuse_env_splice(m.payload, frame, ->(frag : String) { Env.expand(frag) })
        end
      end)

      unless (missing_params = Plan.missing_params(text, options.params)).empty?
        raise PlanError.new(PlanError::Reason::NoPositions, "no such parameter",
          missing_params.map(&.inspect).join(", "), missing_params)
      end
      text, mark_matches, shadowed_marks = mark_text(text, options.auto_mark?, options.marks, params: options.params)
      if (sources = options.ws_messages) && (texts = ws_texts)
        texts.each_with_index do |frame, i|
          marked, matches, shadowed = mark_text(frame, options.auto_mark?, options.marks, sources[i].opcode, options.params)
          texts[i] = marked
          matches.each_with_index { |(_, count), k| mark_matches[k] = {mark_matches[k][0], mark_matches[k][1] + count} }
          shadowed_marks.concat(shadowed)
        end
      end
      # A mark is shadowed only when no part (handshake or frame) added a position.
      shadowed_marks.uniq!
      shadowed_marks.reject! { |token| mark_matches.any? { |(name, count)| name == token && count > 0 } }
      template = Template.parse(text, options.http2? || options.http3?)

      # The template's BASELINE rendering — every position spliced with its own default — and
      # the byte span each default occupies in it. Rendered ONCE here because three things
      # below read it and they must not disagree: the Layer-1 scope gate matches on its request
      # line, the gRPC field resolver reads the message its body carries, and that resolver
      # refuses a `§…§` position that lands in the same body.
      #
      # Rendering the defaults back out (rather than reading the raw marked text) is what makes
      # the three surfaces agree: the TUI's template arrives ALREADY marked, so the raw first
      # line would be `/find?term=§VAL§` there and `/find?term=VAL` from the CLI and MCP.
      baseline, baseline_spans = template.render_spans(template.default_payloads)
      request_target = Gori::Outbound.request_target(baseline)

      # The WebSocket script, when this is a WS run. Built here — after marking, before every
      # guard below — because from this point on `marked` is what the whole builder reads, and
      # the two shapes answer the same protocol (see `Fuzz::WsScript`).
      # BEFORE `build_grpc_fields`, which tests `race_count` for truthiness: an invalid `--race 1`
      # would otherwise be reported as "a gRPC field position and --race cannot combine" and the
      # operator would never learn that a race of 1 is refused on its own terms.
      race_count = validate_race_count(options.config.race_count)
      # Beside the race guard rather than at the `Sender` it feeds, so an unknown preset is
      # refused before the run reads a wordlist off disk or resolves a `.proto` — everything
      # after this point is work the operator does not want done for a run that cannot start.
      tls_preset = validate_tls_preset(options.config.tls_preset)
      ws_script = build_ws_script(options, template, ws_texts)
      if options.config.ws_deflate? && ws_script.nil?
        raise WsError.new("ws_deflate requires a framed WebSocket script, not an HTTP-only run")
      end
      # …and the gRPC field positions, when the run named any. Same seam and the same argument:
      # a composite that concatenates its parts' position lists into one vector (see
      # `Fuzz::GrpcFieldTemplate`), so `marked` stays the one thing the rest of the builder reads.
      grpc_fields = build_grpc_fields(options, template, baseline, baseline_spans,
        request_target, ws_script)
      marked = ws_script || grpc_fields || template
      ws_ignored = ws_script ? ws_ignored_knobs(options.config) : [] of Symbol
      # `detail` = the marks that occur nowhere, comma-joined, so the refusal can name them.
      #
      # A run of ONLY null sets is the third case (#1912): a null payload fills nothing, so with
      # no position it repeats the request as it stands, N times — how a rate is read off a
      # target whose answer varies (a model's reply). Anything that would be dropped without a
      # word is still refused: another kind of set, a processor (it turns a null into a real
      # payload), and a `--mark` or `--auto` that made no position.
      repeat = marked.position_count == 0 && !options.sources.empty? &&
               options.sources.all?(NullPayloads) && options.processors.empty? &&
               mark_matches.empty? && !options.auto_mark? && options.params.empty?
      # A race sends its payloads N at a time when it has any to place, and otherwise N copies
      # of the request as it stands (`Config#race_count`). The copies need no §…§ position and
      # no payload set, so both guards below (NoPositions, NoPayloads) are skipped for them.
      copies = !race_count.nil? && (options.sources.empty? || (marked.position_count == 0 && !repeat))
      validate_stop_on(copies, options.config, options.matcher)
      validate_race_budget(race_count, options.config, options.http2? || options.http3?) if copies
      if marked.position_count == 0 && !race_count && !repeat
        missing = mark_matches.compact_map { |(tok, n)| tok.inspect if n.zero? && !shadowed_marks.includes?(tok) }
        raise PlanError.new(PlanError::Reason::NoPositions, "the template has no §…§ positions", missing.join(", ").presence)
      end
      # Calibration samples a position with a nonce, and a repeat run has none, so it would
      # switch itself off unsaid. A plain `Gori::Error`, for `validate_stop_on`'s reason.
      if repeat && options.config.auto_calibrate?
        raise Gori::Error.new(
          "auto-calibration (`auto_calibrate`/`--ac`) samples a §…§ position, and a run that only " \
          "repeats the request (null payloads, no position) has none. Drop it, or mark a position")
      end
      # The twin of the target's unresolved-token refusal (`resolve_origin`, below), for the same
      # reason: a `¦chain` this run cannot apply leaves the position's payload UNTRANSFORMED on
      # the wire. See `refuse_unrunnable_chains` (the shared validator the Repeater send path
      # also calls).
      refuse_unrunnable_chains(marked.positions, Decoder.shared_registry)
      if !options.commands_allowed? && marked.runs_commands?(Decoder.shared_registry)
        raise CommandsRefused.new("a §…§ position's ¦chain runs a local command",
          commands: Template.command_chains(marked.positions, Decoder.shared_registry).join(" ; "))
      end

      origin = resolve_origin(options)
      if options.http3? && (why = Repeater::H3Engine.plan_refusal(origin.scheme))
        raise PlanError.new(PlanError::Reason::BadTarget, why, origin.scheme)
      end

      # The request-time macro (#1350), validated HERE for the reason every other refusal is:
      # before a wordlist is read or a socket is dialled. Its steps are the FIRST traffic the run
      # produces, and a macro that cannot work must not send a request to find out.
      request_macro = build_request_macro(options, outbound, race_count,
        [text] + (ws_texts || [] of String))
      # The group's own size was judged above, before the macro existed. The steps run once
      # before the group and cannot be split off it, so they count toward the same cap.
      if request_macro && copies
        validate_race_budget(race_count, options.config, options.http2? || options.http3?,
          request_macro.macro_requests(1_i64))
      end

      # Project-derived sets are read HERE, before the sets are paired with the processing
      # pipeline: every surface hands over the same `ProjectSource`, and this is the one place a
      # store is read for a run. Skipped for a race of copies, which draws from no set at all.
      payload_reports = copies ? [] of PayloadFrom::Report : resolve_project_sources(options)
      sets = options.sources.map { |src| PayloadSet.new(src, options.processors) }
      raise PlanError.new(PlanError::Reason::NoPayloads, "no payload sets") if sets.empty? && !race_count

      config = options.config
      matcher = options.matcher
      # Auto-calibration is a Config knob the Matcher enforces, so the two must agree — it
      # was previously synced by hand on two surfaces out of three.
      matcher.auto_calibrate = config.auto_calibrate?
      # Sniper / BatteringRam take ONE shared set; Pitchfork / ClusterBomb take one per
      # position (see Generator's set contract).
      gen_sets = sets.empty? ? [] of PayloadSet : (config.mode.per_position? ? sets : [sets.first])
      # Sets handed over that `Generator` will never draw from. Counted off `gen_sets` and the
      # run's own position count — the two facts `Generator#set_for` actually maps through — so
      # this cannot drift from the contract it reports on. See `Plan#unused_payload_sets`.
      # A repeat run draws its count from set 1, so that one is used.
      unused_sets = Math.max(sets.size - Math.min(gen_sets.size, repeat ? 1 : marked.position_count), 0)
      reused_set_note = reused_set_note(gen_sets.size, marked.position_count) if config.mode.per_position?
      # A payload a field's DECLARATION cannot hold, refused before the first dial — `abc` into
      # an `int32`, an enum name the schema does not carry. Beside `refuse_unrunnable_chains`
      # above and for the same reason its comment gives, over the sets the generator will
      # actually draw from (`gen_sets`, mapped exactly as `Generator#set_for` maps them).
      refuse_unencodable_fields(grpc_fields, gen_sets, template.position_count)
      # Percent-encoding for the QUERY-STRING / FORM-BODY positions, decided ONCE off the
      # template's structure. Here rather than in each surface for the reason this whole
      # builder exists: `--auto`, MCP `auto:true` and the TUI's `^A params` mark the same
      # positions, so they have to encode for the same ones — and the TUI, which has no
      # processor UI at all, could not have opted in by itself.
      # A built-in preset's already-encoded lines, per set. None under a processor: its output
      # is no longer the preset's line.
      preencoded = options.processors.empty? ? gen_sets.map { |s| preencoded_lines(s.source) } : [] of Set(String)
      auto_encode = AutoEncode.build(template, options.processors, options.auto_encode?, preencoded)
      # The shared decoder registry applies each position's inline `¦chain` at render time.
      # Wired here so a new surface cannot forget it and silently send un-transformed payloads.
      #
      # A race of copies is built with NO set, which is how the engine tells it from a sweep sent
      # in groups (`Generator#payload_sets?`); it reads only `Generator#baseline_request`.
      generator = Generator.new(marked, copies ? [] of PayloadSet : gen_sets, config, registry: Decoder.shared_registry,
        auto_encode: auto_encode, run_hooks: options.run_hooks?)
      # gRPC framing, decided ONCE off the seed rendering: a template that declares
      # `content-type: application/grpc` and whose body frames cleanly has a 5-byte length
      # prefix that a payload of a different length will INVALIDATE. gori keeps the operator's
      # bytes either way (P7), but Content-Length gets resynced-and-announced while this
      # declaration got neither — so a sweep in which two of three requests were malformed at
      # the gRPC layer reported `3 sent · 0 errors`. From here the Matcher counts them and the
      # surfaces name it once. A seed that was ALREADY mis-framed is the operator's own parser
      # test and switches this off, because there is nothing left to break.
      matcher.grpc_template = GrpcVerdict.framed_template?(generator.baseline_raw)
      # One parked connection per worker fiber is the ceiling that can ever be checked out
      # at once, so the pool is sized to the (clamped) concurrency the engine will run at.
      #
      # `evidence:` carries the SAME provenance decision the template branch above took, one
      # stage further — to the send seam, where session bindings resolve (`Sender#evidence?`).
      # Skipping `expand_wire` at plan time and then expanding `$id` per send is the shape
      # this whole axis is made of: the run's own `--mark`/`--auto` payload spans protected
      # the operator's payloads while the CAPTURED body around them was still substituted.
      # It reaches all three of the engine's send sites at once — the sweep, the redirect
      # hops, and `calibrate_baseline`, whose nonces are safe but whose CARRIER is this same
      # template rendered with them.
      sender = Sender.new(origin, outbound, http2: options.http2? && !options.http3?,
        http3: options.http3?, verify: options.verify?,
        sni: resolve_sni(options.sni), timeout: config.timeout, overrides: options.overrides,
        # Forced OFF for a WebSocket run, silently. One variation is one session on its own
        # socket, which `WsEngine` closes in its own `ensure` — there is nothing for the pool
        # to park. Silently because `keep_alive` DEFAULTS true, so reporting it as ignored
        # would fire on every WS run for a choice the operator never made; `Plan#pool` is then
        # nil and the surfaces' handshake-count line naturally prints nothing.
        keep_alive: config.keep_alive? && ws_script.nil?,
        idle_conns: config.concurrency.clamp(1, Engine::MAX_CONCURRENCY),
        evidence: options.evidence?, expand_bindings: !options.verbatim?,
        evidence_literals: options.evidence? ? options.evidence_literals : nil,
        preserve_field_case: options.verbatim?,
        ws_idle: config.ws_idle, ws_keep_key: config.ws_keep_key?, ws_deflate: config.ws_deflate?,
        # The run's fingerprint override (#844), validated just above so an unknown name is
        # refused before the first dial rather than applying nothing and dialling with gori's
        # bare hello. `config` — not `options` — is the carrier, because a finished run has to
        # be able to say which handshake produced its results.
        tls_preset: tls_preset, sse: config.sse)
      engine = Engine.new(generator, matcher, sender, config, request_macro)
      # A run that can send nothing (an empty file, a From-above-To range, a `payload_from`
      # that matched nothing) is refused like one with no set. Not on a validation-only build
      # (`PreparedSession`): a stored tab sends nothing, so a zero there is not a refusal.
      if options.run_hooks? && known_zero_total?(engine)
        raise PlanError.new(PlanError::Reason::NoPayloads, "no requests to send", EMPTY_SETS)
      end
      validate_first_group(engine, options, request_macro) if options.run_hooks?
      outbound.halt = ->engine.stopped?
      new(engine: engine, generator: generator,
        matcher: matcher, config: config, origin: origin, template: template,
        http2: options.http2? && !options.http3?, http3: options.http3?,
        request_target: request_target, mark_matches: mark_matches,
        pool: sender.pool,
        rewrites_content_length: config.update_content_length? &&
                                 ContentLength.sync(generator.baseline_raw, false) != generator.baseline_raw,
        unframed_body: unframed_body?(config, generator.baseline_raw),
        chunked_note: chunked_note(options, template, ws_script),
        shadowed_marks: shadowed_marks, unused_payload_sets: unused_sets,
        reused_set_note: reused_set_note, auto_encode: auto_encode,
        ws_script: ws_script, ws_ignored_knobs: ws_ignored, grpc_fields: grpc_fields,
        tls_preset: sender.tls_preset, payload_reports: payload_reports,
        request_macro: request_macro)
    end

    # The `NoPayloads` detail for sets that exist but yield no request.
    EMPTY_SETS = "the payload sets produce 0 requests"

    # nil is "unknown", never zero; an unreadable set is the surface's own total pre-flight to report.
    private def self.known_zero_total?(engine : Engine) : Bool
      engine.total == 0
    rescue
      false
    end

    # See `Plan#reused_set_note`. 1-based, as the operator counts positions and sets.
    private def self.reused_set_note(sets : Int32, positions : Int32) : String?
      return nil unless 0 < sets < positions
      return "position #{positions} has no set of its own and reuses set 1" if sets + 1 == positions
      "positions #{sets + 1}-#{positions} have no set of their own and reuse set 1"
    end

    # The run's macro lane, or nil when it has none (or has it `off`).
    #
    # Refused, in this order and each with the words the operator can act on: no project to read
    # the steps from; a race whose group the cadence cannot cover; a step that cannot run
    # (`Runner.build` names it); a request that can never carry what the steps produce.
    #
    # The race rule is the "unsafe combination" the issue names. A race releases N requests
    # together, so they can only share one value; a cadence shorter than the group would promise a
    # fresh value per request (or per few) that N simultaneous requests cannot have. Refusing is
    # the honest answer — silently sharing would change the test the cadence describes. With
    # `every >= N` a group is never split between two values: the steps run before the group is
    # dialled, and every member carries what they left, which is also exactly the experiment
    # "redeem one single-use token from N connections at once".
    private def self.build_request_macro(options : PlanOptions, outbound : Gori::Outbound,
                                         race : Int32?, candidates : Array(String)) : RequestMacro::Lane?
      spec = options.config.request_macro
      return nil unless spec && spec.active?
      store = options.project || raise RequestMacro::Error.new(
        "a macro reads its steps from the project's Repeater sessions, and this run has no project attached — " \
        "open one (--project / --db), or seed the run from a captured flow or a Repeater session")
      if race
        group = Math.min(race, Engine::MAX_RACE_SIZE)
        if spec.cadence.every < group
          raise RequestMacro::Error.new(
            "a race sends #{group} requests together, so they can only share ONE macro value, " \
            "but this macro runs #{spec.cadence.label} — set the cadence to at least #{group} " \
            "(the macro then runs before the group is dialled), or turn the macro off")
        end
      end
      runner = RequestMacro::Runner.build(spec, store, outbound,
        overrides: options.overrides, verify: options.verify?)
      # Verbatim resolves no `$BIND` either, so it is judged as evidence is.
      literals = options.evidence_literals if options.evidence?
      runner.check_reachable!(candidates, options.verbatim? || (options.evidence? && literals.nil?), literals)
      RequestMacro::Lane.new(spec, runner, "fuzzer")
    end

    # Resolve every `ProjectSource` against the project the surface handed over (#1352). A
    # reading run with no project to read is refused by name rather than reaching `size` and
    # failing there with no context. The reports come back in set order.
    private def self.resolve_project_sources(options : PlanOptions) : Array(PayloadFrom::Report)
      reports = [] of PayloadFrom::Report
      options.sources.each do |src|
        next unless src.is_a?(ProjectSource)
        store = options.project || raise PayloadFrom::Error.new(
          "payload source #{src.spec.label.inspect} reads the project's captured data, and this run has no project to read")
        reports << src.resolve!(store)
      end
      reports
    end

    # Will this run put an UNFRAMED body on the wire? See `Plan#unframed_body?`.
    #
    # Asked through `ContentLength.sync` itself rather than by re-scanning the head here: the
    # two renderings differ EXACTLY when the add path would have fired, and that path's
    # condition — a non-empty body, no `Content-Length`, not chunked — is the question. One home
    # for the rule, so a head spelling that module handles (a bare-LF separator, the mixed
    # `\n\r\n`, a `Transfer-Encoding` that only the last coding makes chunked) cannot be judged
    # one way by the framing check and another by the pass that does the framing.
    #
    # The guard comes first so the healthy default (the knob on, gori frames it) pays no
    # render at all — this runs once per plan build, but `baseline_raw` can be a large capture.
    private def self.unframed_body?(config : Config, raw : Bytes) : Bool
      return false if config.update_content_length?
      ContentLength.sync(raw, true) != ContentLength.sync(raw, false)
    end

    CHUNKED_NOTE = "a payload position is inside a chunked body, whose chunk sizes are sent as written: " \
                   "a payload of another length breaks the framing. Use a Content-Length body to test the value itself"

    # See `Plan#chunked_note`. Over h2 and h3 a body has no chunks.
    private def self.chunked_note(options : PlanOptions, template : Template, ws_script : WsScript?) : String?
      return if options.http2? || options.http3? || ws_script || template.position_count == 0
      bytes, spans = template.render_spans(template.default_payloads)
      data = ContentLength.chunk_data(bytes) || return
      CHUNKED_NOTE if spans.any? { |(from, to)| data.any? { |(a, b)| from >= a && to <= b } }
    end

    # A payload a field's DECLARATION cannot hold, refused before the first dial — the nil-guard
    # kept out of `build` so a run with no field position adds no branch to it.
    private def self.preencoded_lines(source : PayloadSource) : Set(String)
      source.as?(PresetSource).try { |p| Presets.preencoded(p.name).to_set } || Set(String).new
    end

    private def self.refuse_unencodable_fields(grpc_fields : GrpcFieldTemplate?,
                                               sets : Array(PayloadSet), base_count : Int32) : Nil
      return unless grpc_fields
      grpc_fields.refuse_unencodable(sets, base_count, Decoder.shared_registry)
    end

    # The schema-known gRPC field positions this run sweeps, or nil when it named none — in
    # which case every existing sweep keeps the plain `Template` path, byte for byte.
    #
    # The two combinations refused here are genuine incompatibilities rather than inert flags
    # (the inert ones are reported through `ws_ignored_knobs`), and both are refused HERE rather
    # than inside `GrpcFieldTemplate.build` because they are facts about the RUN, not about the
    # message: the resolver would otherwise have to be handed a Config to ask about them.
    private def self.build_grpc_fields(options : PlanOptions, template : Template,
                                       baseline : Bytes, baseline_spans : Array({Int32, Int32}),
                                       request_target : String,
                                       ws_script : WsScript?) : GrpcFieldTemplate?
      return nil if options.grpc_fields.empty?
      if ws_script
        raise GrpcFieldError.new(
          "a gRPC field position and a WebSocket script cannot combine: a field position names " \
          "a declaration in a unary gRPC message, and a WebSocket exchange carries frames. " \
          "Drop the frames to sweep the handshake's request as HTTP")
      end
      if options.config.race_count && options.sources.empty?
        raise GrpcFieldError.new(
          "a gRPC field position and a race (`race_count`/`--race`) without payloads cannot combine: the race " \
          "is then N copies of the request as written, and nothing fills the field. Add a payload set")
      end
      GrpcFieldTemplate.build(template, baseline, baseline_spans, options.grpc_fields, request_target)
    end

    # The marked WebSocket script, or nil when this is an ordinary HTTP sweep.
    #
    # `ws_messages` non-nil IS the "this is a WebSocket run" bit — see `PlanOptions#ws_messages`
    # — so the only question left here is whether the run is COHERENT, and there is exactly one
    # way it can fail to be: frames with no handshake to ride. `WsEngine.replayable?` is the
    # single source of truth for "is this a WebSocket gori can re-establish" (`ws_engine.cr`
    # says so), and its two halves are asked separately below because `--http2` means something
    # different to each.
    #
    # Every surface also refuses this before `Plan.build`, in its own idiom and before anything
    # dials. This is the backstop, not the report.
    private def self.build_ws_script(options : PlanOptions, handshake : Template,
                                     texts : Array(String)?) : WsScript?
      sources = options.ws_messages
      return nil unless sources && texts
      # NO FRAMES = an ordinary HTTP sweep, decided HERE so every surface folds the same way.
      # A handshake-only script is exactly what an HTTP sweep of the same bytes already is, and
      # taking the framed path for it costs a real socket and a real handshake per payload to
      # send nothing — then waits out `WsEngine`'s no-frames branch (HANDSHAKE_TIMEOUT, 15 s)
      # instead of the milliseconds the HTTP sweep takes. Reachable without anyone asking for
      # it: a captured socket the client never wrote to, or one whose only `out` rows were
      # gori's own `[gori]` advisories, seeds an EMPTY list — and a bare `Array` is truthy.
      return nil if sources.empty?
      # `Proxy::WS`, not `WsEngine`'s delegates: those predicates' documented home is the
      # codec, and `WsEngine` is where the REPEATER asks them. Same bytes, same answer, one
      # home. Asked of the MARKED text, so a `--mark` that landed inside the handshake is
      # judged on the head that will actually be sent.
      rendered = String.new(handshake.render(handshake.default_payloads))
      upgrade = Gori::Proxy::WS.upgrade_request?(rendered)
      # RFC 8441 extended CONNECT is the OTHER handshake for the same protocol, and `WsEngine`
      # re-establishes it (#733). It is therefore a coherent carrier for a frame script, and
      # the refusal that used to stand here — "`--http2` and a WebSocket script cannot
      # combine" — would now refuse the very shape a captured h2 socket seeds.
      extended = Gori::Proxy::WS.extended_connect_request?(rendered)
      unless upgrade || extended
        raise WsError.new("#{sources.size} WebSocket frame#{sources.size == 1 ? "" : "s"} were given, " \
                          "but this template declares no WebSocket handshake for them to ride — neither " \
                          "an `Upgrade: websocket` request nor an RFC 8441 extended CONNECT. " \
                          "Seed from a WebSocket flow or repeater session, or drop the frames to sweep it as HTTP")
      end
      # `--http2` still cannot combine with an RFC 6455 UPGRADE handshake: RFC 9113 §8.1 has no
      # h1 upgrade mechanism, so there is nothing for the flag to send. It is the SEED's own
      # transport that decides for an extended CONNECT, and `http2` is true there by
      # construction (`http2 = force_h2 || seed.http2`), which is why the test is on the
      # handshake shape and not on the flag alone.
      if options.http3?
        raise WsError.new("HTTP/3 (`http3`/`--http3`) and a WebSocket script cannot combine: a WebSocket " \
                          "over HTTP/3 is an RFC 9220 extended CONNECT on a QUIC stream, which gori does " \
                          "not speak. Sweep it over HTTP/1.1 or HTTP/2, or drop the frames to sweep the " \
                          "handshake itself as an HTTP/3 request")
      end
      if options.http2? && !extended
        raise WsError.new("HTTP/2 (`http2`/`--http2`) and an `Upgrade: websocket` script cannot combine: HTTP/2 has no " \
                          "upgrade mechanism (RFC 9113 §8.1), so a WebSocket over h2 is opened by an " \
                          "RFC 8441 extended CONNECT instead — which this template is not. Sweep it over " \
                          "HTTP/1.1, or drop the frames to sweep the handshake itself as an h2 request")
      end
      if options.config.race_count
        raise WsError.new("a race (`race_count`/`--race`) and a WebSocket script cannot combine: a race releases " \
                          "the last bytes of N HTTP requests together, and a framed exchange has no such " \
                          "form. Drop the frames to race the handshake")
      end
      frames = sources.map_with_index do |m, i|
        # `http2: false` per part, always: a frame is not an HTTP message, and the flag only
        # ever reaches `Template#http2?`, which nothing on this path reads.
        FrameTemplate.new(Template.parse(texts[i], false), m.opcode, m.shape, m.evidence)
      end
      WsScript.build(handshake, frames)
    end

    # Knobs a WebSocket run cannot honour — see `Plan#ws_ignored_knobs` for why these are
    # reported rather than refused.
    private def self.ws_ignored_knobs(config : Config) : Array(Symbol)
      out = [] of Symbol
      out << :follow_redirects if config.follow_redirects?
      out << :timeout if config.timeout
      out << :auto_calibrate if config.auto_calibrate?
      out
    end

    # The SNI override expanded as the Repeater plan expands it (`FlowRequest.dial_sni`).
    private def self.resolve_sni(raw : String?) : String?
      Repeater::FlowRequest.dial_sni(raw)
    rescue e : Repeater::FlowRequest::DialTargetError
      raise PlanError.new(PlanError::Reason::UnresolvedEnv, e.message.to_s, e.detail)
    end

    # The explicit target when it has one, else the seeding flow's. Blank counts as absent
    # (an agent that sends `"url": ""` means "use the flow's", not "fail").
    private def self.resolve_origin(options : PlanOptions) : Origin
      raw = options.target.presence || options.default_target.presence
      raise PlanError.new(PlanError::Reason::NoTarget, "no target origin") unless raw
      Origin.dial(raw)
    rescue e : Repeater::FlowRequest::DialTargetError
      raise PlanError.new(e.unresolved? ? PlanError::Reason::UnresolvedEnv : PlanError::Reason::BadTarget, e.message.to_s, e.detail)
    end

    # Race mode needs at least two connections in flight together (one is just a send).
    # Refused here — not silently clamped — so the operator sees why a `--race=1` did nothing.
    # Returns the count back so the caller can gate the position/payload guards on it in one go.
    #
    # A `PlanError`, not a bare `Gori::Error`: this is a plan-INPUT refusal, the same family as
    # `NoPositions`/`NoPayloads` above, so it rides the `rescue Fuzz::PlanError` every surface
    # already wraps `Plan.build` in (the CLI closes `outbound` and prefixes `gori run fuzz:`
    # there; a raw `Gori::Error` slipped past that rescue and leaked to the top-level handler).
    private def self.validate_race_count(race_count : Int32?) : Int32?
      if race_count && race_count < 2
        raise PlanError.new(PlanError::Reason::BadRaceCount,
          "race_count must be at least 2 (a race needs at least two connections in " \
          "flight together, or it is just a send)")
      end
      race_count
    end

    # A race group is released whole — splitting it at a budget boundary would break the
    # synchronization it exists for — so a group larger than `max_requests` cannot be clamped
    # to the budget, only refused. Refused HERE, before any dial, so the cap stays a true
    # bound on what leaves gori (#1204); `CappedBackend#send_race` holds the same line at
    # send time. Counts the group as the engine will run it (clamped to `MAX_RACE_SIZE`),
    # plus one warm-up per connection when the run carries one — not over h2/h3, where the
    # group shares one connection and `Sender#send_race` sends no warm-up.
    private def self.validate_race_budget(race_count : Int32?, config : Config, http2 : Bool,
                                          extra : Int64 = 0_i64) : Nil
      return unless (n = race_count) && (cap = config.max_requests) && cap > 0
      conns = n.clamp(1, Engine::MAX_RACE_SIZE).to_i64
      warmup = config.race_warmup && !http2
      needed = (warmup ? conns * 2 : conns) + extra
      return if needed <= cap
      warm = warmup ? " (a warm-up and the race request on each connection)" : ""
      steps = extra > 0 ? " plus #{extra} macro step#{extra == 1 ? "" : "s"} before the group" : ""
      raise PlanError.new(PlanError::Reason::BadRaceCount,
        "a race of #{conns} connections sends #{needed} requests#{warm}#{steps}, over the " \
        "#{cap}-request cap; a race group is sent whole, never split", needed.to_s)
    end

    # The run's fingerprint override, validated. Same shape and same reasoning as
    # `validate_race_count` above: a plan-INPUT refusal, so it rides the `rescue
    # Fuzz::PlanError` every surface already wraps `Plan.build` in. Returns the NORMALISED
    # name, which is what the sender, the pool and the run record all carry.
    # `stop_on` (issue #1240: a match count or a separate condition) cannot ride a race of
    # copies: the one group is released whole, so nothing is left for it to stop. A grouped
    # sweep takes it, and ends after the group that met it.
    #
    # A plain `Gori::Error`, deliberately NOT a `PlanError::Reason`, for the reason
    # `WsError`/`GrpcFieldError` above are not: that enum is `case … in`'d exhaustively across
    # three surfaces, and this refusal reads identically on all of them, so the builder writes
    # the sentence once and every surface's existing `Gori::Error` path carries it.
    private def self.validate_stop_on(copies : Bool, config : Config, matcher : Matcher) : Nil
      return unless copies
      return unless config.stop_after_matches || matcher.stop_condition
      raise Gori::Error.new(
        "a stop condition (`stop_on`/`--stop-on`) cannot combine with a race (`race_count`/`--race`): " \
        "without payloads, a race is N copies of ONE request released together, so nothing is left " \
        "to stop once the first answer is in. Add payloads to send them in groups, or drop the " \
        "stop condition")
    end

    # A grouped sweep whose cap cannot hold its FIRST group would race fewer requests than it
    # says from the start, so it is refused like a race of copies. A later group the cap cuts
    # short is the run reaching its budget, and is reported as that. Judged on the built engine,
    # because a short payload set makes a smaller group.
    private def self.validate_first_group(engine : Engine, options : PlanOptions,
                                          request_macro : RequestMacro::Lane?) : Nil
      return unless engine.grouped? && (size = engine.race_count)
      return unless (cap = options.config.max_requests) && cap > 0
      first = {size.to_i64, engine.total || size.to_i64}.min.to_i32
      validate_race_budget(first, options.config, options.http2? || options.http3?,
        request_macro.try(&.macro_requests(1_i64)) || 0_i64)
    end

    private def self.validate_tls_preset(name : String?) : String?
      if err = Settings.tls_preset_error(name)
        raise PlanError.new(PlanError::Reason::TlsPreset, err, name.try(&.strip))
      end
      Settings.tls_preset_normalize(name)
    end

    ENV_COMMAND_REFUSAL = "an env value supplied a §…§ chain step that runs a local command — " \
                          "name the exec: step in the template itself (an env value may only supply its argument)"
    ENV_SPLICE_REFUSAL = "an env value holding § or ¦ sits next to a §…§ marker and cannot be placed " \
                         "unambiguously — move the token away from the marker, or change the value"
    ENV_EMPTY_DEFAULT_REFUSAL = "an env value is empty and cannot be a §…§ position's whole default " \
                                "(§§ is a literal §) — give the variable a value, or put other text in the marker"
    ENV_CHAIN_REFUSAL = "an env value changed the steps of a §…§ chain — name the steps in the template, or check the value"

    # Why the env expansion of `raw` into `expanded` must not be parsed as a template: nil when it
    # may, else `:misplaced`, `:empty_default`, `:chain` or `:command` (`env_splice_message` words
    # each). `expand` is the SAME pass the caller ran, minus the splice, applied to one raw fragment.
    #
    # `Template.literal_splice` escapes each value for the spot it lands in, but `parse` pairs `§§`
    # greedily from the left, so a value that begins or ends with `§` beside a delimiter still
    # merges with it (`§d§$M`, M=`§x`, made the default `d§`) and no escaping wins that pairing;
    # an EMPTY value as a marker's whole default leaves `§§`, the literal-§ escape. So the parse
    # is CHECKED against the raw template's: the same positions, and every literal run and every
    # default equal to the plain expansion of its raw fragment.
    #
    # A chain is checked step by step: each RAW step (split on the raw chain) expands into the
    # steps its value names, so `§v¦$ENC§` with ENC=`base64|base64` is two steps, as it always was.
    # `:command` when a derived step runs a local command and its raw step does not. An env value
    # may supply a step's ARGUMENT (`exec:$TOOL`, `hmac:$KEY`) or steps that run nothing, never a
    # command step itself: the exec gate (`commands_allowed`, MCP `exec`) judged the template when
    # it was authored, and a value set later (`set_env_var`) would otherwise arm `§v¦$P§` — or add a
    # second command to `§v¦exec:a|$P§`. A literal `exec:$ARG` stays allowed whatever ARG holds.
    # Runs nothing.
    def self.env_splice_refusal(raw : String, expanded : String, expand : String -> String) : Symbol?
      return nil if raw == expanded
      before = Template.parse(raw)
      after = Template.parse(expanded)
      unless same_structure?(before, after, expand)
        return before.positions.any? { |pos| empty_default?(pos, expand) } ? :empty_default : :misplaced
      end
      registry = Decoder.shared_registry
      before.positions.each_with_index do |pos, i|
        steps = expected_steps(pos.chain, expand)
        return :chain unless Decoder.parse_spec(after.positions[i].chain) == steps.map(&.[1])
        steps.each do |(raw_step, step)|
          return :command if Decoder.chain_runs_commands?(registry, step) && !Decoder.chain_runs_commands?(registry, raw_step)
        end
      end
      nil
    end

    # The sentence for a refusal `env_splice_refusal` named.
    def self.env_splice_message(refusal : Symbol) : String
      case refusal
      when :command       then ENV_COMMAND_REFUSAL
      when :empty_default then ENV_EMPTY_DEFAULT_REFUSAL
      when :chain         then ENV_CHAIN_REFUSAL
      else                     ENV_SPLICE_REFUSAL
      end
    end

    # Positions, literal runs and defaults as the raw template spelled them, after expansion.
    private def self.same_structure?(before : Template, after : Template, expand : String -> String) : Bool
      return false unless before.positions.size == after.positions.size
      before.segments.each_with_index do |seg, i|
        return false unless wire_equal?(expand.call(seg), after.segments[i])
      end
      before.positions.each_with_index do |pos, i|
        return false unless wire_equal?(expand.call(pos.default), after.positions[i].default)
      end
      true
    end

    # A position whose whole interior is a default that expands to nothing: `§§` after expansion.
    private def self.empty_default?(pos : Template::Position, expand : String -> String) : Bool
      pos.chain.empty? && !pos.default.empty? && expand.call(pos.default).empty?
    end

    # The steps the expanded chain must hold, each with the RAW step it came from: the raw chain
    # is split first, so its boundaries are the template's, and each raw step then expands into
    # the steps its value names (none for an empty one).
    private def self.expected_steps(chain : String, expand : String -> String) : Array({String, String})
      Decoder.parse_spec(chain).flat_map do |step|
        Decoder.parse_spec(expand.call(step)).map { |derived| {step, derived} }
      end
    end

    # Equal up to the head's LF→CRLF promotion (and the editor's multipart one), which the whole
    # pass applies and a fragment's expansion does not. CR and LF are not template syntax.
    private def self.wire_equal?(want : String, got : String) : Bool
      want == got || want.gsub("\r\n", "\n") == got.gsub("\r\n", "\n")
    end

    private def self.refuse_env_splice(raw : String, expanded : String, expand : String -> String) : Nil
      return unless refusal = env_splice_refusal(raw, expanded, expand)
      raise CommandsRefused.new(ENV_COMMAND_REFUSAL, from_env: true) if refusal == :command
      raise ChainError.new(env_splice_message(refusal))
    end

    # The TEMPLATE-level chain guard, and it is PUBLIC and SHARED (§2.1). It used to have a
    # verbatim twin in `RepeaterView#refuse_unrunnable_chains` — the same scan, in the same
    # words, raising the same envelope. Two copies of a refusal is exactly the drift the
    # "one spelling per fact" rule exists to prevent, so there is one validator now and it
    # lives here in `fuzz/`, with the TUI calling it (`tui/` may depend on `fuzz/`, never the
    # reverse — copying it back up into a surface is what this consolidation forbids).
    #
    # Runs NOTHING. `Template#apply_chains` returns the payload VERBATIM when its chain does not
    # run (`Decoder.run` never raises), so a `§…§` marker whose chain is unknown or names an
    # unusable saved chain would put the RAW value on the wire under a clean-looking send — a
    # corrupted request, not a refusal. This asks the registry (and `ProcessHook.parse_argv` for
    # an `exec:` step) whether each chain COULD run, never whether it succeeds on a value: a
    # refusal before the first dial is the only report a sweep of ten thousand requests can act
    # on, and asking it must have no side effect.
    #
    # Two kinds, both answerable from the registry with no side effect:
    #   * the token resolves to nothing              → unknown converter
    #   * it resolves to an UNUSABLE saved chain      → `Converter#unusable` carries the reason
    # The saved-chain library is why this is not a build-time dry run over each default: a dry
    # run cannot tell "this chain is broken" from "this chain is fine and the DEFAULT value
    # isn't valid input for it" (`base64-decode` over a `§admin§` default raises, and refusing
    # that run would block a legitimate sweep). Asking whether the converter can run at all
    # answers the first and leaves the second — genuinely per-payload — alone.
    def self.refuse_unrunnable_chains(positions : Array(Template::Position),
                                      registry : Decoder::Registry) : Nil
      bad = [] of String
      positions.each do |pos|
        next if pos.chain.empty?
        Decoder.parse_spec(pos.chain).each do |tok|
          # An `exec:` step resolves to no converter by construction (#818). What CAN be asked
          # of it before the first dial is whether its argv tokenizes; whether the command
          # exists is a run-time answer, and one that is allowed to change between now and the
          # send. Asking the registry about it would report "unknown converter" for a chain
          # that is perfectly well formed.
          if Decoder.exec_step?(tok)
            if reason = Decoder.exec_step_error(tok)
              bad << reason
            end
            next
          end
          conv = registry[tok]?
          if conv.nil?
            bad << "#{tok}: unknown converter"
          elsif reason = conv.unusable
            bad << reason # already prefixed with the chain's own name
          end
        end
      end
      return if bad.empty?
      raise ChainError.unrunnable(bad)
    end

    # Wrap every non-overlapping occurrence of a literal `--mark` / MCP `marks` token in
    # `§…§` that does not touch an ALREADY-marked `§…§` region, returning {new text, occurrence
    # count, was any occurrence SKIPPED for that} — one pass, so the count a surface warns with
    # is the number of occurrences this call WRAPPED, and the skip is reported rather than
    # folded into the same `0` a missing token gets (`Plan#shadowed_marks`).
    #
    # That count is the number of positions made except for ADJACENT occurrences, where the
    # pass's OWN closing marker abuts the next opener: `--mark ab` over `?q=abab` splices
    # `§ab§§ab§`, and `parse` folds that into the single position `ab§ab` — the same `§§` seam
    # the skip below is about, from the other direction. Pre-existing and left alone here (the
    # span list is empty for that text, so the skip never runs): closing it turns a corrupt
    # template into a SILENT partial landing, because a token that wrapped one of its two
    # occurrences is reported by neither `shadowed_marks` (count is not 0) nor the CLI's
    # `occ > 1` note — i.e. it would trade this defect for the silence `shadowed_marks` exists
    # to end.
    #
    # BYTE SAFETY — read before reaching for `String#gsub` here. `text` can be a CAPTURE's
    # own bytes (`--flow`, MCP `flow_id`), which may legitimately not be valid UTF-8: a
    # protobuf/gRPC frame, a gzip'd POST, a latin-1 form field. `String#gsub(String, String)`
    # delegates to the CHAR overload as soon as the needle is ONE BYTE long, and Crystal's
    # char iteration substitutes the three bytes of U+FFFD for every byte that is not valid
    # UTF-8 — so the LENGTH of the operator's token silently decided whether the request
    # survived. Measured through `gori run fuzz --request` against a recording origin, on a
    # body `v=1&bin=<ff fe 01 02>&w=2`:
    #
    #   --mark v   →  50 3d 31 26 62 69 6e 3d ef bf bd ef bf bd 01 02 26 77 3d 32   CL 16 → 20
    #   --mark v=  →  50 31 26 62 69 6e 3d ff fe 01 02 26 77 3d 32                  intact
    #
    # …and on the corrupt run gori then printed "the template's Content-Length disagrees with
    # its own body", about a disagreement it had just manufactured. This is the headless twin
    # of the ^K marking defect; the rule is the same one written down under
    # `Fuzz::Template.split_raw_interior` — bytes in, bytes out, never a char walk.
    #
    # Returns `text` ITSELF when the token does not occur, so the common case is
    # byte-identical and allocation-free.
    # The same byte-oriented marking for a run and the tab's no-I/O position preview.
    def self.mark_text(text : String, auto_mark : Bool, marks : Array(String), opcode : Int32? = nil,
                       params : Array(String) = [] of String)
      if auto_mark || !params.empty?
        text = opcode ? Template.auto_mark_payload(text, opcode) : Template.auto_mark(text, params.empty? ? nil : params.to_set)
      end
      shadowed = [] of String
      matches = marks.uniq.map do |token|
        marked, count, skipped = wrap_token(text, token)
        text = marked
        shadowed << token if skipped && count.zero?
        {token, count}
      end
      {text, matches, shadowed}
    end

    # The `--param` names in no query, cookie or body field of `text`, so each marks nothing.
    # Not judged on a template that already carries `§…§`: auto-marking leaves that one alone.
    def self.missing_params(text : String, params : Array(String)) : Array(String)
      return [] of String if params.empty? || text.includes?(Template::MARKER)
      params.uniq.reject do |name|
        Template.parse(Template.auto_mark(text, Set{name})).position_count > 0
      end
    end

    private def self.wrap_token(text : String, token : String) : {String, Int32, Bool}
      return {text, 0, false} if token.empty?
      hay = text.to_slice
      needle = token.to_slice
      return {text, 0, false} if needle.size > hay.size
      marker = Template::MARKER_BYTES
      # The already-marked regions of THIS text. `auto_mark` runs before the marks, and each
      # mark rewrites the text the next one sees, so an occurrence can already be inside a
      # `§…§` pair — wrapping it again makes `§§`, which `Template.parse` reads as the
      # ESCAPED-LITERAL form: the position the operator named silently disappears from the
      # sweep and a literal `§` (0xC2 0xA7) it never typed goes out on the wire. Spans are
      # re-derived per call for that reason, and by BYTE offset because the subject may be a
      # capture's non-UTF-8 bytes (see the note above).
      spans = Template.marked_byte_spans(hay)
      io = IO::Memory.new(hay.size + 8)
      count = 0
      shadowed = false
      i = 0
      # ONE advancing cursor into `spans`, not a scan of all of them per byte (P6): both `i`
      # and the spans are monotonic, so a span that ends BEFORE `i` can never touch a later
      # window either, and the first span left is then the only candidate. The `spans.none?`
      # this replaces ran at every byte offset, i.e. O(bytes × spans) — a 512 KiB `--flow`
      # body with 40 `--auto` positions and 5 marks is ~100M comparisons before the first dial.
      si = 0
      last = hay.size - needle.size
      while i <= last
        if hay[i, needle.size] == needle
          while si < spans.size && spans[si][1] < i
            si += 1
          end
          # TOUCHING, not just overlapping, and not containment. A run straddling a marker
          # boundary would be wrapped into structurally corrupt text — and so would one merely
          # FLUSH against a marker, because `parse` applies the `§§` escape inside an interior
          # too: on `?a=§x§b`, `--mark b` splices `§x§§b§`, which comes back as the SINGLE
          # position `x§b`. The operator's `b` is swallowed (the sweep sends `?a=P`, not
          # `?a=Pb`) and a `§` nobody typed goes out on the wire — the same two harms this
          # skip exists to prevent. One byte of separation is enough: `§x§Z§b§` is two
          # positions. (The advance above is therefore `<`, not `<=`: a span ending AT `i`
          # still touches an occurrence starting there.)
          # An ESCAPED `§§` right after the token is not in `spans` but touches all the same:
          # `5§§` would wrap to `§5§§§`, whose inner `§§` `parse` reads as an escape, so the
          # position becomes `5§` and the capture's literal `§` is swept away with each payload.
          if (si < spans.size && i + needle.size >= spans[si][0]) ||
             hay[i + needle.size, marker.size]? == marker
            shadowed = true
          else
            io.write(marker)
            io.write(needle)
            io.write(marker)
            count += 1
            i += needle.size
            next
          end
        end
        io.write_byte(hay[i])
        i += 1
      end
      return {text, 0, shadowed} if count.zero?
      io.write(hay[i..]) if i < hay.size
      {String.new(io.to_slice), count, shadowed}
    end
  end
end
