require "json"
require "base64"
require "log"
require "../store"
require "../ql"
require "../scope"
require "../paths"
require "../project_registry"
require "../capture_lock"
require "../agent_presence"
require "../repeater/engine"
require "../repeater/h2_engine"
require "../repeater/flow_request"
require "../flow_mapper"
require "../proxy/codec/http1"
require "../fuzz"
require "../decoder"
require "../jwt"
require "../env"
require "../miner"
require "../discover"
require "../discover/adapters"
require "../import/builder"
require "../notes"
require "../probe"
require "./serialize"
require "./request_builder"
require "./tool"
require "./tool_filter"
require "./tools/authorize"
require "./tools/cache_deception"
require "./tools/cache_poisoning"
require "./tools/compare"
require "./tools/diff"
require "./tools/context"
require "./tools/messages"
require "./tools/approval"
require "./tools/approval_request"
require "./tools/host_approvals"
require "./tools/decode"
require "./tools/cookie"
require "./tools/discover"
require "./tools/grpc"
require "./tools/graphql"
require "./tools/env"
require "./tools/flows"
require "./tools/fuzz"
require "./tools/request_macro"
require "./tools/fuzz_runs"
require "./tools/fuzz_clusters"
require "./tools/host_overrides"
require "./tools/session_slots"
require "./tools/import"
require "./tools/intercept"
require "./tools/issues"
require "./tools/jobs"
require "./tools/ws_session"
require "./tools/links"
require "./tools/evidence"
require "./tools/dom"
require "./tools/retest"
require "./tools/steps"
require "./tools/mine"
require "./tools/minimize"
require "./tools/notes"
require "./tools/wordlists"
require "./tools/payload_from"
require "./tools/oast_providers"
require "./tools/oast_sessions"
require "./tools/probe"
require "./tools/projects"
require "./tools/project_archive"
require "./tools/ql"
require "./tools/repeater"
require "./tools/repeater_edits"
require "./tools/rules"
require "./tools/color_rules"
require "./tools/saved_views"
require "./tools/scope"
require "./tools/send"
require "./tools/send_flow_edits"
require "./tools/sequence"
require "./tools/sitemap"
require "./tools/js_refs"

module Gori
  module MCP
    # Maps MCP tool calls to gori's store reads, the repeater engines, and (gated)
    # store writes. Read tools are always exposed; network action tools
    # (`send_request`/`send_websocket`) and write tools
    # (`create_issue`/`update_issue`) are gated behind
    # `allow_actions` — off when the user runs `gori mcp --read-only`. A gated tool
    # is omitted from `tools/list` AND rejected by `call`.
    class Tools
      Log = ::Log.for("mcp.tools")

      # One tool outcome. `is_error` maps to the MCP `isError` flag — a tool-level
      # failure the model is meant to see and recover from, distinct from a
      # JSON-RPC protocol error. Error results also carry a stable machine
      # `error_code` (+ optional `field`, `retryable`, `details`) so a caller can
      # apply policy / auto-recovery without parsing the human `text`. The `Server`
      # surfaces these in `structuredContent`; see `err` and `classify`.
      #
      # `event_flow_id` / `event_note` are for the #124 agent-action feed only (`log_agent_action`)
      # and never reach the client: a handler that knows WHAT it did — the History flow a send
      # recorded, the origin it dialled — says so here, so the operator's feed can link to the
      # flow instead of reading "send_request ok" with no pointer. Carried on the Result rather
      # than re-parsed out of `text`, which can be megabytes.
      # A deferred poll gives its operator-note claim to the server. The server
      # records delivery after a successful flush and releases the claim on every exit.
      record Result, text : String, is_error : Bool = false,
        error_code : String? = nil, field : String? = nil,
        retryable : Bool = false, details : JSON::Any? = nil,
        event_flow_id : Int64? = nil, event_note : String? = nil,
        operator_note : PendingNote? = nil
      # `part` is "response" (the default, and everything this tool ever served) or "request".
      # The request cursor exists because `get_repeater_context` is the ONLY read-back of a
      # repeater's request and it caps at MCP_REPEATER_REQUEST_MAX — so bytes past the cap
      # were unreachable from MCP entirely.
      record BodyChunkOptions, flow_id : Int64?, repeater_id : Int64?, offset : Int64,
        limit : Int32, raw : Bool, part : String = "response", include_sensitive : Bool = false,
        find : String? = nil, max_matches : Int32 = 0, context : Int32 = 0 do
        def request? : Bool
          part == "request"
        end
      end

      # Outcome of the active-tool scope gate, produced by the shared `Gori::Outbound` seam
      # (src/gori/outbound.cr) rather than a per-surface check. `decision` is "in_scope",
      # "out_of_scope", or "unscoped" (no scope rules configured); on MCP all three block
      # unless the caller passed allow_unscoped:true.
      alias ScopeCheck = Gori::Outbound::Verdict

      EMPTY_HASH = {} of String => JSON::Any

      # --- Tool registry --------------------------------------------------------
      #
      # Generated from the `@[Tool]` annotations (mcp/tool.cr) on the handlers themselves,
      # once every `tools/*.cr` reopen has been parsed. Name → handler dispatch and the three
      # flag sets all derive from the same declarations, so a tool is declared once, next to
      # its body, and adding one touches only its own domain file. The action/write split
      # that used to be two hand-kept `case` ladders here is the `gated:` flag.
      macro finished
        {% tools = @type.methods.select(&.annotation(Tool)) %}
        {% for m in tools %}
          {% anns = m.annotations(Tool) %}
          {% if anns.size != 1 %}
            {% raise "#{m.name}: a handler carries exactly one @[Tool] (found #{anns.size}); a tool has one name" %}
          {% end %}
          {% ann = anns[0] %}
          {% if ann.args.size != 1 || !ann.args[0].is_a?(StringLiteral) %}
            {% raise "#{m.name}: @[Tool] takes the tool name as its one positional argument" %}
          {% end %}
          {% for key in ann.named_args.keys %}
            {% unless %w[gated agent_action env_refresh unbound read_only requires permission feature open_world destructive idempotent].includes?(key.stringify) %}
              {% raise "#{m.name}: unknown @[Tool] flag '#{key}' — allowed: gated, agent_action, env_refresh, unbound, read_only, requires, permission, feature, open_world, destructive, idempotent" %}
            {% end %}
          {% end %}
          # The three hint flags spell only the NON-default answer: unstated is the MCP spec's
          # conservative default, so a tool nobody classified stays on the safe side.
          {% keys = ann.named_args.keys.map(&.stringify) %}
          {% for flag in [{"open_world", false}, {"destructive", false}, {"idempotent", true}] %}
            {% if keys.includes?(flag[0]) %}
              {% if ann[flag[0].id] != flag[1] %}
                {% raise "#{m.name}: @[Tool] #{flag[0].id}: takes only #{flag[1]} — the other answer is the spec's default, stated by leaving it out" %}
              {% end %}
              {% if keys.includes?("read_only") ? ann[:read_only] : !ann[:gated] %}
                {% raise "#{m.name}: @[Tool] #{flag[0].id}: is for a writer — a read tool already says openWorldHint:false, and the other two mean nothing on it" %}
              {% end %}
            {% end %}
          {% end %}
          {% if keys.includes?("open_world") && %w[send intercept].includes?(ann[:permission]) %}
            {% raise "#{m.name}: @[Tool] open_world: false on a `#{ann[:permission].id}` tool — that group dials a target, an OAST server or live traffic" %}
          {% end %}
          {% if ann.named_args.keys.map(&.stringify).includes?("permission") %}
            {% unless Gori::Settings::MCP_PERMISSION_KEYS.includes?(ann[:permission]) %}
              {% raise "#{m.name}: @[Tool] permission: must be one of #{Gori::Settings::MCP_PERMISSION_KEYS}" %}
            {% end %}
          {% elsif ann[:agent_action] %}
            {% raise "#{m.name}: @[Tool] agent_action needs a `permission:` group — an agent action is a mutation or an outbound send, and the operator's Preferences switch for it has to reach it" %}
          {% end %}
          {% if ann.named_args.keys.map(&.stringify).includes?("feature") %}
            {% unless Gori::Settings::MCP_FEATURE_KEYS.includes?(ann[:feature]) %}
              {% raise "#{m.name}: @[Tool] feature: must be one of #{Gori::Settings::MCP_FEATURE_KEYS}" %}
            {% end %}
          {% end %}
          {% if ann.named_args.keys.map(&.stringify).includes?("requires") %}
            {% unless ann[:requires].is_a?(ArrayLiteral) && !ann[:requires].empty? %}
              {% raise "#{m.name}: @[Tool] requires: must be a non-empty array of tool names" %}
            {% end %}
            {% for required in ann[:requires] %}
              {% unless required.is_a?(StringLiteral) %}
                {% raise "#{m.name}: every @[Tool] requires: entry must be a string literal" %}
              {% end %}
              {% unless tools.any? { |candidate| candidate.annotation(Tool)[0] == required } %}
                {% raise "#{m.name}: required MCP tool #{required} is not registered" %}
              {% end %}
            {% end %}
          {% end %}
          {% if ann.named_args.keys.map(&.stringify).includes?("read_only") %}
            {% if ann[:read_only] == !ann[:gated] %}
              {% raise "#{m.name}: @[Tool] read_only: #{ann[:read_only]} is what `gated: #{ann[:gated] ? true : false}` already implies — drop it, or the exception list stops being readable" %}
            {% end %}
          {% end %}
          # On the EFFECTIVE value, not on the spelled one: the default (`!gated`) is where
          # this fails open. `agent_action: true` with no `gated: true` would otherwise land
          # in READ_ONLY_TOOLS and tell a client it may run an outbound send unattended.
          {% if (ann.named_args.keys.map(&.stringify).includes?("read_only") ? ann[:read_only] : !ann[:gated]) && ann[:agent_action] %}
            {% raise "#{m.name}: @[Tool] agent_action is read-only here — an agent action is a mutation or an outbound send, so it needs `gated: true` (and must not carry `read_only: true`)" %}
          {% end %}
        {% end %}

        # Dispatch by tool name; nil when `name` is not a tool at all. A handler taking an
        # argument receives the call's argument hash, a zero-argument one is called bare.
        # `gated:` wraps the call in `gated { }` (refused under --read-only).
        private def dispatch_tool(name : String, h) : Result?
          case name
          {% for m in tools %}
            {% ann = m.annotation(Tool) %}
            {% invoke = m.args.empty? ? m.name : "#{m.name}(h)".id %}
            when {{ ann[0] }} then {% if ann[:gated] %}gated { {{ invoke }} }{% else %}{{ invoke }}{% end %}
          {% end %}
          end
        end

        # Every tool name the dispatcher answers to, in declaration (require) order.
        TOOL_NAMES = {{ tools.map { |m| m.annotation(Tool)[0] } }}

        # Required companion tools, declared next to the handlers and used by `--tools` to
        # keep a selected workflow's documented calls available. `ToolFilter` closes this
        # graph transitively after applying the operator's include/exclude patterns.
        TOOL_DEPENDENCIES = {
          {% for m in tools %}
            {% ann = m.annotation(Tool) %}
            {% if ann.named_args.keys.map(&.stringify).includes?("requires") %}
              {{ ann[0] }} => {{ ann[:requires] }},
            {% end %}
          {% end %}
        }

        # tool name → the Preferences permission group that switches it off (`permission:`).
        # A tool absent here is served whatever the switches say.
        TOOL_PERMISSIONS = {
          {% for m in tools %}
            {% ann = m.annotation(Tool) %}
            {% if ann.named_args.keys.map(&.stringify).includes?("permission") %}
              {{ ann[0] }} => {{ ann[:permission] }},
            {% end %}
          {% end %}
        } of String => String

        # tool name → the Preferences feature switch (`Settings::MCP_FEATURES` key) that exposes
        # it (`feature:`). A tool absent here is Core and stays exposed.
        TOOL_FEATURES = {
          {% for m in tools %}
            {% ann = m.annotation(Tool) %}
            {% if ann.named_args.keys.map(&.stringify).includes?("feature") %}
              {{ ann[0] }} => {{ ann[:feature] }},
            {% end %}
          {% end %}
        } of String => String

        # Tools refused under `gori mcp --read-only` (`gated: true`).
        GATED_TOOLS = Set(String){ {{ tools.select { |m| m.annotation(Tool)[:gated] }.map { |m| m.annotation(Tool)[0] }.splat }} }

        # Tools whose call is recorded in the event feed as an agent action (#124);
        # `agent_action: true`, reasoning in mcp/tool.cr.
        AGENT_ACTION_TOOLS = Set(String){ {{ tools.select { |m| m.annotation(Tool)[:agent_action] }.map { |m| m.annotation(Tool)[0] }.splat }} }

        # Tools that re-read the project env vars before running (R2-3); `env_refresh: true`,
        # reasoning in mcp/tool.cr.
        ENV_REFRESH_TOOLS = Set(String){ {{ tools.select { |m| m.annotation(Tool)[:env_refresh] }.map { |m| m.annotation(Tool)[0] }.splat }} }

        # Tools that work with no project store open; `unbound: true`.
        UNBOUND_SAFE = Set(String){ {{ tools.select { |m| m.annotation(Tool)[:unbound] }.map { |m| m.annotation(Tool)[0] }.splat }} }

        # Tools that neither mutate anything nor dial out — what `annotations.readOnlyHint`
        # tells a client, and what decides whether it can run one without asking the human.
        # `!gated` by default (that IS what `--read-only` serves), overridden by the
        # `read_only:` flag on the two populations where the two disagree; reasoning and the
        # whole exception list in mcp/tool.cr.
        {% read_only = tools.select { |m| m.annotation(Tool).named_args.keys.map(&.stringify).includes?("read_only") ? m.annotation(Tool)[:read_only] : !m.annotation(Tool)[:gated] } %}
        READ_ONLY_TOOLS = Set(String){ {{ read_only.map { |m| m.annotation(Tool)[0] }.splat }} }

        # Writers that state a hint's non-default answer (`open_world: false`, `destructive:
        # false`, `idempotent: true`); reasoning in mcp/tool.cr.
        CLOSED_WORLD_WRITERS = Set(String){ {{ tools.select { |m| m.annotation(Tool).named_args.keys.map(&.stringify).includes?("open_world") }.map { |m| m.annotation(Tool)[0] }.splat }} }
        ADDITIVE_TOOLS       = Set(String){ {{ tools.select { |m| m.annotation(Tool).named_args.keys.map(&.stringify).includes?("destructive") }.map { |m| m.annotation(Tool)[0] }.splat }} }
        IDEMPOTENT_TOOLS     = Set(String){ {{ tools.select { |m| m.annotation(Tool)[:idempotent] }.map { |m| m.annotation(Tool)[0] }.splat }} }
      end

      # A live OAST listening session held server-side across tool calls (oast_start →
      # oast_poll/oast_payload → oast_stop). Ephemeral to this MCP process.
      private class OastMcpSession
        getter provider : Oast::Provider
        getter session : Oast::Session
        getter http : Oast::Http
        getter kind_label : String
        property seen = Oast::SeenWindow(String).new
        # Callbacks caught but not yet returned, as serialized rows (`oast_callback_json`, so
        # each holds at most its capped bytes): a poll answers within the reply budget and the
        # rest wait here for the next one (#1659). interactsh hands a hit over once, so leaving
        # it unseen would not bring it back.
        getter pending = [] of String
        # The `oast_sessions` row this handle was RESUMED from (nil for an ad-hoc oast_start).
        # Set means the handle is a project listener: oast_poll persists what it catches and
        # stamps last_poll_at, and oast_stop keeps the registration instead of dropping it.
        getter store_session_id : Int64?

        def initialize(@provider, @session, @http, @kind_label, @store_session_id : Int64? = nil)
        end
      end

      # Fuzz-run safety rails (a single tool call must never launch an unbounded
      # flood, and the in-memory result buffer can't grow without bound).
      FUZZ_MAX_REQUESTS    = 100_000_i64
      FUZZ_MAX_CONCURRENCY =         100
      FUZZ_MAX_STORED      =      10_000
      # …of which at most this many may be NON-MATCHED rows (errored, chain-swallowed,
      # re-sent, truncated). A sub-budget, not a second cap: rows arrive in send order and
      # `FUZZ_MAX_STORED` is a hard stop, so one shared FIFO lets a target that starts
      # resetting — or a Sandbox that refuses every send — fill all 10,000 slots with failures
      # before the first match lands, and `fuzz_results{matched_only:true}` then reports zero
      # findings for a run that had them. Matches are never displaced; see `store_fuzz_result`.
      FUZZ_MAX_STORED_UNMATCHED = 1_000
      # …and at most this much text: a row's payloads, error and extracted values, any of which
      # can be a page long.
      FUZZ_MAX_STORED_BYTES = 64_i64 * 1024 * 1024
      # What the rows of every FINISHED fuzz job may hold together: `MAX_JOBS_RETAINED` jobs of
      # the size above would be 6 GB. Past it the longest-finished jobs lose their rows and keep
      # their counters and clusters (`trim_fuzz_rows`).
      FUZZ_MAX_RETAINED_BYTES = 256_i64 * 1024 * 1024
      # Ceiling on History flows recorded per run (record_history), so `all` on a
      # huge run can't unboundedly grow the project database. An ALIAS of the engine constant,
      # not a second 5_000: `gori run fuzz --record-history` reads the same one, and two copies
      # of a cap that the comments call shared is how they end up different.
      FUZZ_HISTORY_MAX = Fuzz::HistoryRecord::MAX
      # Ceiling on how many times ONE job may log from its per-event rescues. Those sit on
      # the per-result path, so a persistent failure logs once per request sent; a client
      # that does not drain stderr then fills the pipe and parks the job fiber, wedging the
      # job at `:running`. The count itself is never capped — only the writes.
      DRAIN_LOG_CAP = 20

      # Permission denials are useful audit facts, but an agent may retry the same unavailable
      # tool in a loop. Keep one Activity marker per tool/group in this MCP process and current
      # project binding; the event feed itself keeps its existing 50k-row project cap. No call
      # arguments are copied into the event.
      PERMISSION_DENIAL_EVENT_KIND = "agent_permission_denied"

      # Param-miner safety rails (same intent as the fuzz caps).
      MINE_MAX_REQUESTS    = 100_000_i64
      MINE_MAX_CONCURRENCY =         100
      MINE_MAX_STORED      =      10_000

      # Sequencer (token randomness) safety rails.
      SEQUENCE_MAX_REQUESTS    = 100_000_i64
      SEQUENCE_MAX_GOAL        =      20_000
      SEQUENCE_MAX_CONCURRENCY =          20
      SEQUENCE_MAX_STORED      =      20_000 # tokens kept in memory for the analysis

      # Authorize (access-control replay) safety rails. The run's size is `flows × identities`
      # and BOTH halves are caller-supplied, so the cap is on the product rather than on
      # either factor — a 500-row query under four identities is two thousand requests on a
      # target from one tool call.
      AUTHORIZE_MAX_SENDS  = 2_000
      AUTHORIZE_MAX_FLOWS  =   500 # rows a `query` may contribute
      AUTHORIZE_MAX_STORED =   500 # replayed requests kept in memory for authorize_results

      # Discover (spider + brute) safety rails.
      DISCOVER_MAX_REQUESTS    = 100_000_i64
      DISCOVER_MAX_CONCURRENCY =         100
      DISCOVER_MAX_STORED      =      20_000
      DISCOVER_MAX_DEPTH       =          12

      MCP_REPEATER_REQUEST_MAX = 16 * 1024

      # Caps for `get_repeater_context{include_response_body}`. Same numbers `list_fuzz_runs`
      # uses for its own inlined bodies, so a caller does not have to learn two budgets.
      # `MCP_REPEATER_BODY_ROWS` bounds how many rows of one page get a BLOB read at all —
      # `repeaters_mcp` leaves `response_body` out on purpose, and a 500-row listing that
      # hydrated every one of them would be the `get_flow`-vs-`flow_row` mistake at scale.
      MCP_REPEATER_BODY_DEFAULT = 2 * 1024
      MCP_REPEATER_BODY_MAX     = 64 * 1024
      MCP_REPEATER_BODY_ROWS    = 10

      # Ceiling on concurrently-live OAST listening sessions (each holds an Oast::Http
      # socket until oast_stop). Bounds the leak from an agent that starts sessions and
      # never stops them; well above any realistic out-of-band test.
      MAX_OAST_SESSIONS = 32

      # Ceiling on how many finished jobs each of the five async-job maps
      # (@jobs/@mine_jobs/@sequence_jobs/@discover_jobs/@authorize_jobs) retains. The server is
      # long-lived (it outlives a single call), and a completed job holds its whole
      # buffered result set (up to FUZZ_MAX_STORED etc.) for the process lifetime, so
      # a long session issuing many *_start calls would grow memory without bound.
      # A new *_start evicts the OLDEST terminal jobs down to this cap; :running jobs
      # are never evicted (their fibers still reference them and a poller may return).
      MAX_JOBS_RETAINED = 100

      # Default inlined-body cap for body_mode:preview (full uses Serialize::MAX_TEXT).
      BODY_PREVIEW_BYTES = 2048

      # The inlined-body cap when a call names neither `body_mode` nor `max_body_bytes` and the
      # body can be paged afterwards (#1394). `full` used to be that default: up to 64 KB —
      # ~16k tokens — per get_flow, on the call an agent makes most, to read a flow whose body
      # it usually only needs the start of. Most API bodies still fit whole; a larger one is cut
      # here with a `more` pointer naming the chunk tool (`Serialize.emit_body`).
      AUTO_BODY_BYTES = 8 * 1024

      # The `more` pointer on a body the default cap cut, naming where the rest is.
      private def body_more_hint(source : String, what : String = "body") : String
        "cut at #{AUTO_BODY_BYTES} bytes by the default body_mode — get_response_body_chunk{#{source}} " \
        "pages the whole #{what}; body_mode:\"full\" inlines up to #{Serialize::MAX_TEXT} bytes"
      end

      # Whether this call left the body size to the default — no `body_mode` and no POSITIVE
      # `max_body_bytes`: a 0/negative one "falls back to the mode default" (`body_return_opts`),
      # and with no mode that default is this one, not the 64 KB full cap.
      private def body_auto?(h) : Bool
        !present?(h, "body_mode") && !int(h, "max_body_bytes").try(&.positive?)
      end

      # Ceiling on the `decoder` tool's returned output string. A Decoder step can
      # produce up to 32 MiB (Decoder::MAX_OUT); returning that inline would swamp
      # the JSON-RPC channel, so truncate the display string and flag it.
      DECODER_MAX_OUTPUT = 256 * 1024

      # Tools may start *unbound* (`store` nil): project lifecycle + pure-compute tools
      # work immediately; traffic/action tools return NO_PROJECT until switch/create binds a DB.
      # `bind_error` is set when the process WANTED a project and could not open it (a
      # corrupt/absent db, an unreadable projects dir). It only ever accompanies an unbound
      # start, and it is cleared the moment a bind succeeds — see `bind_project`.
      def initialize(@store : Store?, @allow_actions : Bool, @verify_upstream : Bool,
                     @project_name : String? = nil, @project_slug : String? = nil,
                     @db_path : String? = nil, @selection_source : String? = nil,
                     @workspace_root : String? = nil, @project_id : String? = nil,
                     @bind_error : String? = nil, @tool_filter : ToolFilter? = nil,
                     denied_permissions : Set(String)? = nil, asked_permissions : Set(String)? = nil,
                     disabled_features : Set(String)? = nil, @defer_operator_delivery : Bool = false)
        # A copy, never the caller's set: a later mutation there must not reach this server.
        @denied_permissions = denied_permissions.try(&.dup) || Set(String).new
        # Never both: a group the operator switched off is off, whatever else asked for it.
        @asked_permissions = (asked_permissions.try(&.dup) || Set(String).new) - @denied_permissions
        @disabled_features = disabled_features.try(&.dup) || Set(String).new
        @permission_denial_log_db_path = @db_path
        @permission_denials_logged = Set({String, String}).new
        # The binding table (#501) is built ONCE per bound project and kept, not rebuilt per
        # call: an MCP server is long-lived and IS an extraction source — `send_request` goes
        # through `Repeater::Sender`, so a `$SESSION` bound by a login here has to still be
        # bound on the next tool call. Rebuilding it per call would silently make every
        # binding write-only.
        @bindings = nil.as(Gori::Bindings?)
        # The slots' refresh runner for the bound project (#1233) — see `bind_binding_layer`.
        @refresher = nil.as(Gori::SessionRefresh::Runner?)
        # The peer's clientInfo, delivered by the initialize handshake — which can arrive
        # before OR after a project is bound, so both `client_seen` and `announce_presence`
        # know how to fill the other's gap.
        @client_name = nil.as(String?)
        @client_version = nil.as(String?)
        @presence = nil.as(AgentPresence?)
        # #1090: the feed's end when this store was bound. `operator_messages{since:0}` reads
        # from here, never from the project's first day — taken NOW, at bind, not at the first
        # call: a message the operator sends between attach and the agent's first poll is
        # exactly the one the poll layer exists to carry.
        @messages_floor = @store.try(&.last_event_id) || 0_i64
        # Where the piggyback (`pending_operator_note`) has read to. Its own cursor rather than
        # the floor: it must never re-attach a message it already handed over, and a read-only
        # server — which cannot record the delivery that would retire it — would otherwise put
        # the same line on every tool result for the rest of the session.
        @messages_cursor = @messages_floor
        if s = @store
          reconcile_env_syntax(s)
          bind_project_network(s)
          Env.load_project(s)
          bind_binding_layer(s)
        end
        announce_presence
        @jobs = {} of String => FuzzJob
        @mine_jobs = {} of String => MineJob
        @sequence_jobs = {} of String => SequenceJob
        @discover_jobs = {} of String => DiscoverJob
        @authorize_jobs = {} of String => AuthorizeJob
        @ws_jobs = {} of String => WsSessionJob
        @oast_mcp = {} of String => OastMcpSession
        @job_seq = 0
        @shutting_down = false
        # switch_project reopens @store; @owns_store tracks whether WE opened the
        # current one (and must close it on the next switch). The initial store is
        # owned by the caller (the `gori mcp` command), so it starts false.
        # When started unbound, every store Tools opens is owned by Tools.
        @owns_store = false
        # Short-lived confirmation tokens issued by delete_project(dry_run) →
        # {db_path, issued_at_ms}. A real delete must present a matching, unexpired one.
        @delete_tokens = {} of String => {String, Int64}
        # Set for the duration of ONE `call` when the surface can answer "has the client
        # cancelled the request I am serving?" — see `call` and `cancel_signal`.
        @cancelled = nil.as(Proc(Bool)?)
        # The tool that `call` is serving, for a shared helper whose advice depends on which
        # arguments the caller has (`ql_unknown_field_error`'s `ids` hint).
        @calling = nil.as(String?)
        # #1090: operator messages a route in THIS process is mid-way through handing over.
        # Three readers share one feed — the courier, the tool-result carry and
        # `operator_messages` — and the delivery ROW that keeps them from repeating each other
        # is only written once a hand-off has finished. A `codex queue` parks its fiber for up
        # to ten seconds; the tool call the agent makes in that window would find the message
        # unclaimed and carry it a second time. An id in here is "somebody is already on it".
        @in_flight_messages = Set(Int64).new
        @buffered_message_ids = nil.as(Set(Int64)?)
      end

      # Operator messages a route in this process carried while the store could not record it
      # (`--read-only` has no writer). The delivery row is what keeps the courier and the
      # tool-result carry from repeating each other, so without one each sent what the other
      # had. Message ids belong to one feed: cleared when the server re-anchors on another.
      getter carried_here = Set(Int64).new

      # Bound-only helpers call this after the unbound gate; raises only on internal misuse.
      private def store : Store
        s = @store
        raise "internal: tool invoked without a bound project" unless s
        s
      end

      def unbound? : Bool
        @store.nil?
      end

      # The LIVE store, or nil while unbound — for the courier, which must re-read it every
      # tick because `bind_project` swaps it. Never cache the answer.
      def current_store : Store?
        @store
      end

      # The database file `current_store` reads, normalized for comparison.
      def current_db_path : String?
        @db_path.try { |d| File.expand_path(d) }
      end

      # Bumped by every bind that re-anchors the operator-message cursors (`bind_project`), and
      # only by those: the courier keys its own cursor on it, so a rebind to the database
      # already served (a new Store object over the same feed) keeps its place, while A→B→A,
      # or a project deleted and recreated at the same path, starts over as `Tools` does.
      getter feed_generation = 0_i64

      # The client's self-declared name from the handshake (`claude-code`, …), nil before it.
      def client_name : String?
        @client_name
      end

      # …and its self-declared version. Read by the usage log's session line.
      def client_version : String?
        @client_version
      end

      # What `MCP::UsageLog` may say about a call's arguments: the NAMES of the declared ones
      # that were passed, sorted, and how many undeclared ones came with them. An undeclared
      # key is the model's free text, so it is counted and never returned; `_`-prefixed keys
      # are JSON-RPC's own envelope (`unknown_args`) and are neither. A tool this server does
      # not list has no declared set and answers with nothing.
      def usage_args(name : String, args : JSON::Any) : {Array(String), Int32}
        named = [] of String
        extra = 0
        if (allowed = declared_args[name]?) && (h = args.as_h?)
          h.each_key do |key|
            if allowed.includes?(key)
              named << key
            elsif !key.starts_with?('_')
              extra += 1
            end
          end
        end
        {named.sort!, extra}
      end

      # Whether `arg` is an argument `name` declares — the gate on the one other argument
      # name the usage log writes, the `field` an error blames, which for an unknown-argument
      # refusal is the caller's own spelling.
      def declares_arg?(name : String, arg : String) : Bool
        declared_args[name]?.try(&.includes?(arg)) || false
      end

      # The active `--tools` filter, or nil when the whole catalogue is served. Read by
      # `Server#filter_note`, which has to say that the surface was narrowed on purpose.
      getter tool_filter : ToolFilter?

      # Whether `tools/list` would show `name` under the active `--tools` filter.
      #
      # Everything BUT the --read-only gate, deliberately — this answers "would this tool be
      # here if the gate were lifted", which is the question the read-only sentence in
      # `instructions` asks (it names what restarting would restore). So it reads the filter
      # and the operator's Preferences switches, neither of which a restart without
      # --read-only reverses. Every other reader wants `serves?` below.
      def advertises?(name : String) : Bool
        ((f = @tool_filter).nil? || f.allows?(name)) && denied_permission(name).nil? &&
          disabled_feature(name).nil?
      end

      # The Preferences permission group (`Settings::MCP_PERMISSIONS` key) that withholds
      # `name` on this server, or nil when it is served as far as the switches go.
      def denied_permission(name : String) : String?
        Tools.denied_permission(@denied_permissions, name)
      end

      def self.denied_permission(denied : Set(String)?, name : String) : String?
        return nil if denied.nil? || denied.empty?
        held_group(denied, name)
      end

      # Writers outside the `scope` group that move the fence all the same: a host override
      # decides which address an in-scope name is dialled at. Each is held to `scope` AS WELL AS
      # its own group, the way `exec` is an additional gate, so no stored setting reads looser.
      FENCE_TOOLS = Set{"add_host_override", "update_host_override", "delete_host_override"}

      # The group among `groups` that `name` sits behind: its own, or `scope` for a fence writer.
      def self.held_group(groups : Set(String), name : String) : String?
        if (key = TOOL_PERMISSIONS[name]?) && groups.includes?(key)
          return key
        end
        "scope" if FENCE_TOOLS.includes?(name) && groups.includes?("scope")
      end

      # The Preferences feature (`Settings::MCP_FEATURES` key) that withholds `name` on this
      # server, or nil when it is enabled (or Core).
      def disabled_feature(name : String) : String?
        Tools.disabled_feature(@disabled_features, name)
      end

      def self.disabled_feature(disabled : Set(String)?, name : String) : String?
        return nil if disabled.nil? || disabled.empty?
        (key = TOOL_FEATURES[name]?) && disabled.includes?(key) ? key : nil
      end

      # The groups switched off on this server, in Preferences order — for `instructions`.
      def denied_groups : Array(Settings::McpPermission)
        Settings.mcp_permission_groups(@denied_permissions)
      end

      # The tab features turned off on this server, in Preferences order — for `instructions`
      # and `UsageLog`.
      def disabled_feature_groups : Array(Settings::McpFeature)
        Settings.mcp_feature_groups(@disabled_features)
      end

      # The features `--tools` left out whole, in Preferences order: not one tool of theirs is
      # selected. One the operator switched off is `disabled_feature_groups`', and says so there.
      def filtered_feature_groups : Array(Settings::McpFeature)
        return [] of Settings::McpFeature unless f = @tool_filter
        kept = TOOL_FEATURES.compact_map { |name, key| key if f.allows?(name) }.to_set
        Settings::MCP_FEATURES.reject { |feat| kept.includes?(feat.key) || @disabled_features.includes?(feat.key) }
      end

      # The group that refuses THIS call, or nil. The name decides for almost every tool; the
      # arguments decide for the few whose one mode sends and whose other does not, and they
      # are listed here rather than inside each handler so a new one has one place to go.
      #
      # `groups` is the set asked about: the denials here, the asks for `approval_gate`.
      private def call_denied_permission(name : String, h) : String?
        call_permission(name, h, @denied_permissions)
      end

      private def call_permission(name : String, h, groups : Set(String)) : String?
        return nil if groups.empty?
        if key = Tools.held_group(groups, name)
          return key
        end
        # `exec` is refused inside the handlers instead: see `exec_refusal`.
        return "write" if groups.includes?("write") && call_writes?(name, h)
        return nil unless groups.includes?("send")
        call_sends?(name, h) ? "send" : nil
      end

      # A tool outside `write` whose one argument writes: a file (`export_openapi`), or a
      # repeater the send tool saves or rewrites. It sits behind `write` for that call.
      private def call_writes?(name : String, h) : Bool
        case name
        when "export_openapi"    then describes?(h, "output_path")
        when "send_request"      then bool_arg(h, "save_as_repeater", false)
        when "minimize_repeater" then bool_arg(h, "apply", false)
        when "probe_confirm"     then bool_arg(h, "save", true)
        else                          false
        end
      end

      # Whether this call of a tool outside the `send` group dials anyway: the one mode of
      # `probe_scan` / `graphql_schema` that sends, or a probe mode raised to an active one.
      private def call_sends?(name : String, h) : Bool
        case name
        when "probe_scan"     then bool_arg(h, "active", false)
        when "graphql_schema" then bool_arg(h, "send", false)
          # Raising the mode arms the capture pipeline's AUTOMATIC active probes, so it
          # is a send by proxy; lowering it (or a label that is not a mode) is not.
        when "set_probe_mode"
          str(h, "mode").try { |m| Probe::Mode.values.find(&.label.==(m.strip.downcase)) }.try(&.probes_actively?) || false
        else false
        end
      end

      # Whether `tools/list` actually carries `name` — the `--tools` filter AND the
      # `--read-only` gate, which are two different reasons a tool is absent and only one of
      # which a restart reverses. Anything that tells the agent what it can CALL has to ask
      # this one: `instructions` used to offer `delete_project` on a read-only server, where
      # it is neither listed nor runnable.
      def serves?(name : String) : Bool
        Tools.serves?(@tool_filter, @allow_actions, name, @denied_permissions, @disabled_features)
      end

      # How many tools this server's `tools/list` carries.
      def served_count : Int32
        TOOL_NAMES.count { |name| serves?(name) }
      end

      # The ONE home for "is it in tools/list", asked of the two flags rather than of a
      # server: `serves?` above reads it per name, `gori mcp` counts it for the start-up
      # banner and refuses a `--tools` spec that leaves it empty. A second spelling of this
      # rule is how the banner came to promise all 179 tools on a server about to advertise 62.
      # `denied` is the third reason (MCP permissions), `disabled_features` the fourth (MCP features).
      def self.serves?(filter : ToolFilter?, allow_actions : Bool, name : String,
                       denied : Set(String)? = nil, disabled_features : Set(String)? = nil) : Bool
        (filter.nil? || filter.allows?(name)) && (allow_actions || !GATED_TOOLS.includes?(name)) &&
          denied_permission(denied, name).nil? && disabled_feature(disabled_features, name).nil?
      end

      # …and the whole set of them, in declaration order.
      def self.served_names(filter : ToolFilter?, allow_actions : Bool,
                            denied : Set(String)? = nil,
                            disabled_features : Set(String)? = nil) : Array(String)
        TOOL_NAMES.select { |name| serves?(filter, allow_actions, name, denied, disabled_features) }
      end

      # The guide's catalogue table is checked against the `tools/list` array under
      # these flags (#1137). Built on a detached, storeless instance, which is exact rather than an
      # approximation: the listing may not vary with anything on the connection (the
      # 2026-07-28 MUST that `Tools#list` already keeps), so which project is bound cannot
      # change a byte of it. A storeless `Tools` opens nothing and announces nothing.
      def self.catalogue_json(filter : ToolFilter?, allow_actions : Bool,
                              denied : Set(String)? = nil,
                              disabled_features : Set(String)? = nil) : String
        tools = new(nil, allow_actions, true, tool_filter: filter,
          denied_permissions: denied, disabled_features: disabled_features)
        tools.catalogue_json
      end

      # The ONE rounding of a catalogue's size into the KB the banner prints and the guide's
      # table states — the spec checks the table with this, so the two cannot round apart.
      def self.catalogue_kb(bytes : Int32) : Int32
        (bytes / 1024.0).round.to_i
      end

      # `tools/list ~203 KB`, or the bytes when there is less than half a KB of it: a
      # one-tool `--tools` spec used to be reported as "~0 KB", the one line whose job is the
      # cost saying there is none.
      def self.catalogue_weight(bytes : Int32) : String
        kb = catalogue_kb(bytes)
        kb.zero? ? "tools/list #{bytes} bytes" : "tools/list ~#{kb} KB"
      end

      # Where `operator_messages` starts reading (see `initialize` / `bind_project`).
      def messages_floor : Int64
        @messages_floor
      end

      # Take an operator message out of the other readers' hands for the length of one
      # hand-off, or answer false when somebody already has it. Released in the caller's
      # `ensure`: a claim that leaks is a message this process would never carry again, which
      # is the one direction this layer must not err in.
      def claim_message(id : Int64) : Bool
        return false if @in_flight_messages.includes?(id)
        @in_flight_messages << id
        true
      end

      def release_message(id : Int64) : Nil
        @in_flight_messages.delete(id)
      end

      # How far the tool-result carry has read. Exposed for the reason `Courier#cursor` is: the
      # rule this cursor keeps — advance past what was SCANNED, never past what matched, and
      # advance even when nothing goes out — is only observable from here, and the one time it
      # was not pinned it silently stopped advancing at all.
      def messages_cursor : Int64
        @messages_cursor
      end

      # The LIVE project binding. `bind_project` (switch_project, and create_project when it
      # auto-binds) rewrites every one of these mid-session, so anything that reports the
      # binding has to ask HERE rather than keep the copy it was constructed with — a second
      # copy is a second answer, and the one the server held went stale the moment a switch
      # landed while still being read out as the server's configuration (#1003).
      # Only what a reader outside this class actually asks for. `project_id`/`db_path` stay
      # private: nothing reports them from out here, and a getter with no caller is a contract
      # no one is keeping.
      getter project_name : String?
      getter project_slug : String?
      getter selection_source : String?
      getter workspace_root : String?
      getter bind_error : String?

      # Re-read what a send expands or overlays: the per-project `$KEY` env vars from the store
      # into the process global (Settings.project_env_vars), the global env / User-Agent
      # sections of settings.json, and the session-slot list. Cheap: a stat, one settings-row
      # read + a JSON parse (Env.load_project). The project half is a no-op when unbound. The
      # parsed Array is assigned synchronously within `call` (no fiber yield between read and
      # assign), so an in-flight async job fiber — which already expanded its template at
      # build time and does not re-read env during the run — never sees a torn value.
      private def refresh_project_env : Nil
        # A PEER's grammar switch, first. An MCP server reads `Settings.env_syntax` once at startup
        # and lives for hours, so a `gori settings env-syntax` run in the operator's terminal left
        # this process answering `list_env.syntax` with the grammar it was born under AND writing
        # rows in that grammar into a database the switch had already marked the other way — rows
        # the reconcile then skips forever, because `from == to`. `follow_disk` adopts, re-spells
        # this project and hands back what it did; `Log` is this surface's only channel, since
        # STDOUT belongs to JSON-RPC.
        Gori::EnvMigration.follow_disk(@store, @db_path, @project_name).each { |line| Log.info { line } }
        # The GLOBAL halves, after the grammar: settings.json's `$ENV.KEY` table (#1217) and the
        # `$GEN.USER_AGENT` corpus (#1218). Both are read at every send, and this process loaded
        # them once at startup — so a token the operator rotated or deleted in another terminal
        # went on leaving from here. A `stat` when the file has not moved (`reload_section`).
        Settings.reload_env_from_disk
        Settings.reload_user_agents_from_disk
        return unless s = @store
        Env.load_project(s)
        # RELOAD the existing table rather than replacing it: an extract rule may have been
        # added by the TUI or `gori run` since the last call, but the VALUES this process
        # observed are its own and must survive the refresh.
        @bindings.try(&.reload)
        # And the session-slot LIST (#1216), which `Env.overlay_slot` applies at every send.
        # `Bindings#reload` re-reads the extract rules only, so a slot a peer deleted or edited
        # kept overlaying its old headers until a slot tool happened to call `fresh_slots`.
        # `SessionSlots#reload` drops the active pointer when its slot is gone, and is one row
        # read when nothing moved.
        @bindings.try(&.slots).try(&.reload)
      end

      # The GLOBAL halves of the three libraries that merge settings.json with the project —
      # saved views (#1215), Match&Replace rules and colour rules/custom colours — re-read before
      # every tool, as the TUI re-reads them on its peer tick. Every handler that lists, resolves,
      # validates a name against or mutates one of them reads the class properties this process
      # loaded at startup, so a peer's `gori run views add --scope global` was an unknown view
      # here until a restart. A `stat` each when the file has not moved (`reload_section`);
      # section-only, so nothing else this process holds is clobbered.
      private def refresh_global_libraries : Nil
        Settings.reload_saved_views_from_disk
        Settings.reload_rewriter_from_disk
        Settings.reload_colormarker_from_disk
        # And the global scan rules (a `probe_scan` runs them, `exec` ones included), OAST
        # providers and hostname overrides (read at every dial), for the same reason.
        Settings.reload_scan_rules_from_disk
        Settings.reload_oast_providers_from_disk
        Settings.reload_hostname_overrides_from_disk
      end

      # THE token-grammar reconcile for this surface (#env.syntax). Both bind sites call it — the
      # constructor above and `bind_project` (switch_project / an auto-binding create_project) —
      # because an MCP server binds a project at either, and a re-spelling that only happened at
      # startup would leave a switched-to project reading its own drafts as literal text.
      #
      # BEFORE the binding layer and the project env layer are read out of the store, like the TUI's
      # `Session.open`. Reported through `Log`, which is this surface's only channel: STDOUT belongs
      # to JSON-RPC, and a notice on it would be a protocol violation rather than a notice.
      private def reconcile_env_syntax(s : Store) : Nil
        return unless path = @db_path
        name = @project_name || File.basename(File.dirname(path))
        lines = Gori::EnvMigration.reconcile(s, path, name).try(&.notices) || [] of String
        Settings.take_env_syntax_global_migration.try { |g| lines << g.line }
        lines.each { |line| Log.info { line } }
      end

      # Install this project's network overrides (#538) — the third caller of the loader the
      # TUI's `Session.open` and the CLI's `open_store` also use, so `send_request`, `fuzz_start`
      # and friends dial through a project's pinned upstream on its timeouts instead of the
      # global ones. `bind: false`: the MCP server never opens a listening socket (OAST polls a
      # remote collector, it does not listen), so the two bind keys do not apply here.
      #
      # Bind time only, like `bind_binding_layer` and unlike `refresh_project_env`. Env vars
      # need the per-call reload because MCP itself read-modify-WRITES them; nothing on this
      # surface writes a network override, so the only staleness window is a TUI edit made
      # after the server bound — one `switch_project` away from being picked up.
      private def bind_project_network(s : Store) : Nil
        Settings.load_project_network(s, bind: false)
        # The project's gRPC `.proto` schema rides the same bind-time hook (#823): nothing
        # on this surface WRITES the descriptor path, so like the network overrides its only
        # staleness window is a TUI edit made after the server bound.
        Gori::Protobuf::Schemas.load_project(s)
      end

      # Publish this project's extract rules as `Env`'s send-time layer. Same per-project
      # global the TUI's `Session.open` and the CLI's `open_store` install, so `$SESSION`
      # means one thing on all three surfaces.
      #
      # …and the slots' REFRESH runner beside it (#1233), replaced on every bind so a
      # `switch_project` cannot refresh the previous project's slot. An automatic refresh is
      # gated STRICTLY (`Outbound.agent` with no waiver): a send's own `allow_unscoped` does not
      # extend to a login request gori decided to make. Its steps verify upstream TLS exactly as
      # `send_request` does (`--insecure-upstream`), or a lab target would take the send and
      # refuse every login.
      private def bind_binding_layer(s : Store) : Nil
        b = Gori::Bindings.load(s, Gori::SessionSlots.load(s))
        @bindings = b
        Env.layer = b
        @refresher = Gori::SessionRefresh::Runner.new(s, b, -> { agent_outbound(Scope.load(s), false, waiver: false, approval: false) },
          verify: @verify_upstream).install
      end

      # Drop any previous project's marker and lay one down beside the CURRENTLY bound
      # database (#815) — so the marker follows the store across `switch_project`/`create_project`,
      # and an unbound server (no `@db_path`) lays none. `announce` is best effort and never
      # raises, so this is safe to call from the constructor and from any bind path.
      private def announce_presence : Nil
        @presence.try(&.close)
        @presence = nil
        return unless p = @db_path
        @presence = AgentPresence.announce(p, client: @client_name,
          client_version: @client_version, read_only: !@allow_actions,
          selection_source: @selection_source)
      end

      # The peer's name: carried once by the `initialize` handshake, and on EVERY request
      # under the stateless revision (`_meta["io.modelcontextprotocol/clientInfo"]`), which
      # is why this returns early when nothing moved — `update` rewrites the marker file,
      # and a per-call rewrite would put a file write on the hot path of every tool call.
      # Same shape `AgentPresence#update_capture` already keeps for the capture bit.
      #
      # Store it for the next announce and, if a marker already exists, fill its name in place.
      def client_seen(name : String?, version : String?) : Nil
        return if @client_name == name && @client_version == version
        @client_name = name
        @client_version = version
        @presence.try(&.update(name, version))
      end

      # Called from `Server#run`'s ensure, after the worker has drained — so no in-flight
      # `switch_project` can re-announce behind our back. Idempotent.
      def release_presence : Nil
        @presence.try(&.close)
        @presence = nil
      end

      # --- Closed argument value sets ------------------------------------------
      #
      # One list per argument whose reader accepts a FIXED set of strings. Each is read
      # twice: by `enumprop`, which puts it in the tool's JSON Schema as `enum`, and by the
      # reader's own refusal message. Two readers, one list, so the two can never disagree.
      #
      # Why the schema needs them at all: an MCP client hands the MODEL the schema, not the
      # reader. With the values spelled out only in the description's prose the model had to
      # infer the set from a sentence, and when it inferred wrong the call came back refused
      # and it guessed again — a retry loop that costs a round trip per guess and reads, from
      # the outside, as a flaky server. `enum` is the one field a client can both show and
      # validate against before the call is ever made.
      #
      # Derived from the domain type wherever one exists (`Store::RuleOp.values.map(&.label)`
      # rather than a copy of its labels), so a member added there reaches the agent with no
      # second edit. That drift is not hypothetical: `update_rule` and `preview_rule` both
      # described `op` without `pipe` while their reader had accepted `pipe` all along.
      #
      # Deliberately NOT here: `create_color_rule`'s `color`, whose set grows with the
      # project's custom colours, and `tls_preset`, which also takes `""` to clear. An `enum`
      # is a promise about every future call; a set that moves under the client belongs in
      # prose. `payload set` / `processor` specs are mini-DSLs, not values.
      RULE_SCOPES    = Store::RuleScope.values.map(&.label)
      RULE_TARGETS   = Store::RuleTarget.values.map(&.label)
      RULE_PARTS     = Store::RulePart.values.map(&.label)
      RULE_OPS       = Store::RuleOp.values.map(&.label)
      RULE_MATCHES   = Store::MatchKind.values.map(&.label)
      RESPOND_KINDS  = Store::RespondKind.values.map(&.label)
      FAULT_KINDS    = Store::FaultKind.values.map(&.label)
      SEVERITIES     = Store::Severity.values.map(&.label)
      ISSUE_STATUSES = Store::Status.values.map(&.label)
      LINK_OWNERS    = Store::LinkOwnerKind.values.map(&.label)
      LINK_REFS      = Store::LinkRefKind.values.map(&.label)
      EXTRACT_KINDS  = Gori::ExtractKind.values.map(&.label)
      # request/response as the two HALVES of one exchange — which pane to diff, which side a
      # probe rule reads, which stored blob to page. Its own list rather than a reuse of
      # `RULE_TARGETS`: those happen to be the same two words today, and a member added to the
      # rewriter's target enum has nothing to say about which half of a flow to read.
      MESSAGE_SIDES = %w[request response]
      # How much of a response body `get_flow`/`send_request` inline. `full` is the default
      # and is also spellable, so a caller can say it rather than omit the argument.
      BODY_MODES = %w[none preview full]
      MOVE_DIRS  = %w[up down]
      # `list_*` and `create_view` differ: a saved view can also be a BUILTIN, which is
      # readable but not writable, so only the read side offers it.
      VIEW_SCOPES_R = %w[builtin project global]
      # The event feed's `source` column, as written by every producer.
      EVENT_SOURCES = Store::EVENT_SOURCES
      # …and its `actor` column: the surface that acted, or nothing. Written only where a surface
      # demonstrably did (`log_agent_action`, `ConfigLog.record`, the evidence-freeze line), never
      # defaulted — see `Store#insert_event` for why an ambient default would be worse than the
      # empty column.
      EVENT_ACTORS          = Gori::FlowSource::Surface.values.map(&.token)
      FUZZ_MODES            = Fuzz::Mode.names
      MINE_LOCATIONS        = Miner::Location.values.map(&.label)
      DISCOVER_CONTAINMENTS = Discover::Containment.values.map(&.label)
      # The string spellings of `record_history`. It also takes the booleans send_request
      # spells this argument with (true = all, false = none), which `"type":"string"` never
      # advertised either way — the enum makes the three real values precise without
      # narrowing anything the schema had promised.
      RECORD_HISTORY_MODES = %w[none matched all]
      # both/request/response — the intercept direction, and (minus `both`) the two sides a
      # probe rule and a diff pane name.
      INTERCEPT_DIRECTIONS = %w[both request response]
      # What `intercept_set_direction`'s schema enum admits: the documented spellings plus the
      # `requestonly` / `responseonly` that `intercept_list` reports, which
      # `Interceptor::Direction.from_arg?` reads back (#1433). A schema-checking client would
      # otherwise refuse the value it was just handed.
      INTERCEPT_DIRECTION_ARGS = INTERCEPT_DIRECTIONS + %w[requestonly responseonly]
      # The out-of-band provider kinds, for `oast_start`'s `provider` and the saved-provider
      # tools' `kind` — one list, because they are one set and both readers run it through
      # `Oast::ProviderKind.parse?`.
      OAST_KINDS = Oast::ProviderKind.values.map(&.label)

      # Unbound because the START-UP bind FAILED reads differently from unbound by design:
      # naming the failure here is the only place an agent (which never sees our stderr)
      # can learn that its configured project is broken rather than merely unselected —
      # and the recovery is the same one sentence either way.
      private def no_project : Result
        if reason = @bind_error
          return err("no project bound — the configured project could not be opened: #{reason}; " \
                     "#{project_recovery}.", "NO_PROJECT")
        end
        err("no project bound; #{project_recovery}", "NO_PROJECT")
      end

      # How to get OUT of the unbound state, named from what `tools/list` actually carries.
      #
      # This sentence used to read "call list_projects, create_project, or switch_project
      # first" whatever the server was serving, and under `--tools='list_*,get_*,send_request'`
      # two of those three names came back `-32602 unknown tool`: an agent following the only
      # recovery it was given, to tools this process had been started without. Same rule as
      # `Server#advertised` (#1136).
      private def project_recovery : String
        return no_binder_recovery if unbindable?
        # An empty search or a failed startup is never consent to create or overwrite a project.
        return PROJECT_WRITE_WARNING unless serves?("switch_project")
        existing = PROJECT_BINDERS.select { |n| n != "create_project" && serves?(n) }
        hint = "call #{existing.join(", ")} before traffic tools"
        serves?("create_project") ? "#{hint}. #{PROJECT_WRITE_WARNING.capitalize}" : hint
      end

      PROJECT_WRITE_WARNING = "use create_project only for an explicitly requested write"

      # The whole recovery path, in the order an agent walks it: find the project, then bind
      # it. One list, read by the sentence above and by the two tool descriptions that point
      # at it.
      PROJECT_BINDERS = %w[list_projects create_project switch_project]

      # …of which only these two BIND. `list_projects` reads a listing and changes nothing,
      # so a server that serves it alone can tell the agent which projects exist and then
      # refuse every one of them — the retry loop #1142 exists to stop, arrived at from the
      # other side. `Server#unbound_note` has always drawn this line ("list_projects to see
      # available projects" vs. the two that "pick"); the recovery sentence now draws it too.
      PROJECT_PICKERS = %w[switch_project create_project]

      # True when nothing this server advertises can move it onto a project. That is an
      # operator decision made at start-up (`--tools`), not something a call can undo, and
      # both the tool-facing sentence below and `gori mcp`'s start-up log read it from here.
      def unbindable? : Bool
        PROJECT_PICKERS.none? { |n| serves?(n) }
      end

      # …and what to say when it is. Lower-case and lead-in-less so each caller supplies its
      # own punctuation; `Server#unbound_note` appends the same words to `instructions`, so
      # the first text the model reads and the error it hits ten calls later agree.
      NO_BINDER_RECOVERY = "this server advertises no project-selection tool, so no call can " \
                           "bind one — the operator must restart gori mcp with a project " \
                           "(--project/--db), or include switch_project in --tools"

      # …with every fix that applies: when the operator's "Manage projects" switch removed the
      # binders, `--tools` alone cannot bring them back, and when both did, either alone fails.
      def no_binder_recovery : String
        return NO_BINDER_RECOVERY unless denied_permission("switch_project")
        fixes = ["allow \"Manage projects\" in gori Settings › AI › MCP permissions"]
        fixes << "include switch_project in --tools" if (f = @tool_filter) && !f.allows?("switch_project")
        "this server advertises no project-selection tool, so no call can bind one — the " \
        "operator must restart gori mcp with a project (--project/--db), or #{fixes.join(" and ")}"
      end

      # How a hint says "add a scope rule": the tool while this server serves it, the operator
      # once `--read-only`, `--tools` or the "Change scope & sandbox" switch has taken it away —
      # a hint naming a tool the agent cannot call is a dead end it will try anyway.
      def add_scope_rule_hint : String
        serves?("add_scope_rule") ? "add a scope rule with add_scope_rule" : "ask the operator to add a scope rule"
      end

      # Whether this server lets the agent make each fix a SCOPE_BLOCKED remedy names: add an
      # include rule, or delete (or narrow) the EXCLUDE rule that matched. One the agent cannot
      # make is named as the operator's (`Outbound.remedy`).
      def can_add_include? : Bool
        serves?("add_scope_rule")
      end

      def can_edit_exclude? : Bool
        serves?("delete_scope_rule") || serves?("update_scope_rule")
      end

      def scope_remedy(verdict : ScopeCheck, passes_exclude : Bool = false) : String
        Outbound.remedy(verdict, waiver_spelling, add_include: can_add_include?, edit_exclude: can_edit_exclude?,
          waiver_passes_exclude: passes_exclude)
      end

      # "Change scope & sandbox" is off: this server may not move the fence, by a scope tool, by
      # the per-call waiver, or by a writer outside the group that moves it (`FENCE_TOOLS`).
      def scope_denied? : Bool
        @denied_permissions.includes?("scope")
      end

      # Off, or in ask with no answer covering the call in flight: what this call brings is not
      # the operator's choice, so it may not carry a fence of its own (`import_project`).
      def scope_held? : Bool
        scope_denied? || approval_asks.includes?("scope")
      end

      # How a refusal spells the waiver, or nil on a server that does not serve it.
      def waiver_spelling : String?
        scope_denied? ? nil : "allow_unscoped:true"
      end

      # `allow_unscoped` lifts the scope allowlist for one call, so with "Change scope & sandbox"
      # off it is not served: it leaves every schema (`tool`), and a call that sets it is told who
      # can lift it. In ask it stays, and waits for the operator's approval of the host
      # (`outbound_approval`). A false or null is dropped, as `strip_withheld` drops one.
      private def strip_waiver(name : String, h : Hash(String, JSON::Any)) : Hash(String, JSON::Any) | Result
        return h unless scope_denied? && (v = h["allow_unscoped"]?)
        declared_args # lists the catalogue, which is what fills `@waiver_tools`
        return h unless @waiver_tools.includes?(name)
        if !v.raw.nil? && bool_value(v) != false
          return err("'allow_unscoped' is not served here: the operator switched \"Change scope & sandbox\" off in " \
                     "gori Settings › AI › MCP permissions, so this server sends only where the project's " \
                     "scope rules allow. Ask the operator to add a scope include rule.", "TOOL_DISABLED",
            field: "allow_unscoped")
        end
        h.reject("allow_unscoped")
      end

      # The tools whose schema carried `allow_unscoped` before `tool` withheld it.
      @waiver_tools = Set(String).new

      private def withhold_waiver(name : String, sb : SchemaBuilder) : Nil
        return unless scope_denied? && sb.properties.any? { |(pname, _)| pname == "allow_unscoped" }
        @waiver_tools << name
        sb.properties.reject! { |(pname, _)| pname == "allow_unscoped" }
      end

      # `Outbound.agent` spelled for this server's refusals: the ones a core engine phrases
      # (retest, session refresh, gRPC reflection) then offer the agent's own waiver and fix.
      # `waiver` is left nil for a caller with no allow_unscoped to pass. `approval: false` is a
      # send no agent call names (a session slot's refresh steps), which a group in `ask` does
      # not hold — the call that triggered it was the one asked about.
      def agent_outbound(scope : Scope, allow_unscoped : Bool, *, waiver : Bool = true,
                         approval : Bool = true) : Outbound
        # The one home of "no waiver while the group is off": a caller that reads the flag past
        # `strip_waiver`, or lifts the allowlist for the agent on its own, gets none either.
        allow_unscoped &&= !scope_denied?
        held = approval ? outbound_approval(allow_unscoped) : nil
        # Under an asked-for waiver the allowlist stays on, and the approval decides (#1585).
        ob = Outbound.agent(scope, allow_unscoped && !held.try(&.waiver))
        ob.approval = held
        ob.waiver = waiver_spelling if waiver
        ob.can_add_include = can_add_include?
        ob.can_edit_exclude = can_edit_exclude?
        ob
      end

      # Ceiling (seconds) a delete_project dry-run confirmation token stays valid.
      DELETE_TOKEN_TTL = 300

      getter? allow_actions : Bool

      # Raised by the fuzz arg-builders; converted to an is_error Result with a clean
      # message instead of a generic "tool error".
      class FuzzArgError < Exception
      end

      # Immutable audit metadata for a fuzz/mine run — the target and the pacing/
      # budget knobs plus start time, so a result set is self-describing evidence.
      record JobAudit,
        target : String,
        rate : Float64?,
        concurrency : Int32,
        max_requests : Int64?,
        started_at_ms : Int64

      # What every background job carries, whatever it runs: its id, where it stands, how it
      # ended, the stop request, and the project it ran in. Each kind adds its own counters.
      abstract class Job
        getter id : String
        # :running until the runner fiber lands it terminal; each kind names its own terminal
        # states.
        property status : Symbol = :running
        property error_msg : String? = nil
        property? truncated = false
        property ended_at_ms : Int64? = nil
        property stop_requested_at_ms : Int64? = nil
        # Set by `finalize_job` once the runner fiber is out. `status` alone is not "still
        # running": a non-terminal ErrorEvent or a drain rescue flips it to :error while the
        # engine keeps sending and reading the project, so `live?` asks this as well.
        property? finalized = false

        # Still sending: :running, or :error while the runner fiber has not finalized (the
        # engine outlives a drain error). The one predicate busy, stop, wait and eviction ask.
        def live? : Bool
          status == :running || (status == :error && !finalized?)
        end

        getter audit : JobAudit
        getter db_path : String?

        def initialize(@id : String, @audit : JobAudit, @db_path : String?)
        end

        def stop : Nil
          @stop_requested_at_ms ||= Time.utc.to_unix_ms
          halt
        end

        # Tell the run itself to wind down.
        private abstract def halt : Nil
      end

      # A background fuzz run, polled by fuzz_status / fuzz_results. The runner fiber
      # only mutates these fields (single-threaded scheduler → no lock needed); the stored
      # results are capped at FUZZ_MAX_STORED and are NOT matched-only — see
      # `store_fuzz_result` for the six things a row can be kept for. `fuzz_results
      # {matched_only:true}` is the filter for a caller that wants only the matches.
      class FuzzJob < Job
        getter total : Int64?
        # `status`: :running | :done | :budget_exhausted | :condition_met | :stopped | :error.
        # :budget_exhausted is a DISTINCT terminal state from :done so a run that hit the
        # request budget before checking every candidate is not read as an exhaustive "0
        # matches"; :condition_met (issue #1240) is the run's own `stop_on` ending it — it
        # reached its goal, which is why it is neither :done (not exhaustive) nor :stopped
        # (nobody pressed stop).

        # The sentence naming what the run's `stop_on` met, when `status == :condition_met`;
        # nil otherwise. Reported by `fuzz_status` so an agent reads WHY the run ended early.
        property stop_reason : String? = nil
        # The `index` of the result that tripped it (`Fuzz::DoneEvent#stop_index`, issue #1270)
        # — set with `stop_reason`, and what a `save_results` run records as `stop_index`.
        property stop_index : Int64? = nil
        property sent = 0_i64
        # Requests on the wire (`Fuzz::Progress#requests`): the `max_requests` unit.
        property requests = 0_i64
        property matched = 0_i64
        property errors = 0_i64
        # Rows that failed (`Fuzz::Progress#failed`): `errors` also counts retry attempts.
        property failed = 0_i64
        # Rows answered as a rate limit (`Fuzz::Progress#limited`).
        property limited = 0_i64
        # Rate-limited answers the run waited out and re-sent (`Fuzz::Progress#backed_off`).
        property backed_off = 0_i64
        # What auto-calibration dropped and kept, and the run's slowest row when it stands out
        # (`Fuzz::Progress#calibrated_out`, `#raw_echoes`, `#slowest`).
        property calibrated_out = 0_i64
        property raw_echoes = 0_i64
        property slowest : Fuzz::SlowRow? = nil
        # Refused before the socket — see `Fuzz::Backend#blocked`. Tracked separately from
        # `errors` because a caller cannot act on a number that mixes "the target timed out"
        # with "gori never sent this".
        property blocked = 0_i64
        property blocked_reason : String? = nil
        # Requests that left a STALE gRPC length prefix, out of those scanned (see
        # `Fuzz::Progress#grpc_stale`). Zero for every non-gRPC run, and fuzz_status omits the
        # fields entirely then.
        property grpc_stale = 0_i64
        property grpc_requests = 0_i64
        property grpc_stale_reason : String? = nil
        # WebSocket sessions that came back with a non-fatal ADVISORY, and the first one's
        # sentence (`Fuzz::Progress#ws_notes`). Zero for every non-WebSocket run, and
        # `fuzz_status` omits the pair entirely then.
        # This job took the FRAMED WebSocket path. Read by the history recorder, which must not
        # write a manufactured WebSocket flow — and must keep writing ordinary ones for a
        # `ws_http_only` run over the same handshake bytes. See `Fuzz::HistoryRecord#record`.
        property? websocket = false
        # The run was `verbatim`: over h2/h3 its field names went out in the case they were
        # written, and the history recorder has to file them that way.
        property? preserve_field_case = false
        property ws_notes = 0_i64
        property ws_note_reason : String? = nil
        # Whether the run asked for `reframe_grpc` — read only to word `grpc_stale_prefix_reason`,
        # since the remedy an agent should act on differs by whether it already passed it.
        property? reframe_grpc = false
        # `fuzz_start{include_sensitive}`: unmask a cookie / credential-header extractor's
        # values in this job's rows (#1592). Off by default, as `list_history{columns}`.
        property? include_sensitive = false
        # The TLS fingerprint override every send in this run presented (#844), or nil for the
        # destination policy's. Held on the JOB so `fuzz_start`, `fuzz_status` and
        # `fuzz_results` can all say WHICH HANDSHAKE produced this result set — the A/B the
        # override exists for is only readable if the run says which side it was.
        property tls_preset : String? = nil
        # Optional permanent writer. The live result buffer below remains capped and selective;
        # this adapter receives every ResultEvent and writes the complete run independently.
        property persistence : Fuzz::Persistence? = nil
        property? persistence_finished = false
        # The `record_history` rows not yet committed, held here for the shutdown flush.
        property history : Fuzz::HistoryRecord::Batch({Fuzz::Result, String})? = nil
        # A terminal failure observed while the drain must stay logically running until Done
        # flushes the permanent tail; otherwise project switching can rebind the store mid-job.
        property? terminal_error = false
        # How many times the drain / history-record rescues have fired for this job. Those
        # rescues log, and they sit on the per-EVENT path: a persistent failure (a broken
        # store, a full disk) fires once per result, so an unbounded log would write one
        # stderr line per request sent. An MCP client that does not drain stderr fills the
        # 64 KB pipe, `Log` then blocks the job fiber, every fuzz worker parks on
        # `@events.send`, and the job wedges at `:running` — which also blocks
        # `switch_project`/`delete_project` for the rest of the session. Callers still see
        # the true count in `error_msg`; only the LOGGING is capped (see LOG_CAP).
        property drain_errors = 0
        # Every result's response shape (#1351), fed before the selective row cache below, so
        # `fuzz_results{clusters:true}` counts the whole run rather than the rows it kept.
        getter clusters = Fuzz::Clusters.new
        getter results = [] of Fuzz::Result
        # How many payload indices from 0 have ALL completed. Results land as they finish, out
        # of index order, so while the run is live a row can still arrive BELOW one already
        # paged — an offset over the whole set then skipped and repeated rows. Below this mark
        # nothing can land any more, so `fuzz_results` pages only that part until the job ends.
        getter done_prefix = 0_i64
        # Completed indices past `done_prefix`: about the concurrency window. A result the
        # engine loses (a worker that raised) stalls the mark, and this set grows by every
        # later index until the job ends.
        @done_ahead = Set(Int64).new

        def note_done(index : Int64) : Nil
          return if index < @done_prefix
          @done_ahead << index
          while @done_ahead.delete(@done_prefix)
            @done_prefix += 1
          end
        end

        # Once the job is terminal `pageable?` stops reading the mark, so the set is dead weight:
        # up to FUZZ_MAX_REQUESTS indices on a stalled run, kept for every retained job.
        # Reassigned, not `clear`ed: Hash#clear keeps its buckets.
        def release_ordering : Nil
          @done_ahead = Set(Int64).new
        end

        # Whether `fuzz_results` may page this row now (see `done_prefix`).
        def pageable?(r : Fuzz::Result) : Bool
          status != :running || r.index < @done_prefix
        end

        # How many of `results` the matcher REJECTED — the counter `FUZZ_MAX_STORED_UNMATCHED`
        # is enforced against, so a run's failures can never crowd its findings out of the
        # buffer. Kept as a count rather than derived with `results.count(&.matched?)`, which
        # would walk up to 10,000 rows on every stored result.
        property unmatched_stored = 0
        # What `results` holds of `FUZZ_MAX_STORED_BYTES`.
        property stored_bytes = 0_i64
        # The rows were let go to keep `FUZZ_MAX_RETAINED_BYTES`.
        getter? results_emptied = false
        @first_error_class : String? = nil

        # What `results` holds of `FUZZ_MAX_RETAINED_BYTES`: the rows themselves count beside
        # their text, which most rows have next to none of.
        def retained_bytes : Int64
          stored_bytes + results.size.to_i64 * sizeof(Fuzz::Result)
        end

        # The class of the first failure kept, so an agent can tell a closed port from a TLS
        # mismatch without paging rows.
        def first_error_class : String?
          @first_error_class ||= results.each { |r| (c = Fuzz::Shape.error_class(r.error)) && break c.label }
        end

        # Reassigned, not `clear`ed, which would keep the buffers.
        def empty_results : Nil
          first_error_class
          @results = [] of Fuzz::Result
          @result_flow_ids = [] of Int64?
          @result_flow_source_refs = [] of String?
          @stored_bytes = 0_i64
          @results_emptied = true
        end

        # History flow ids for the stored results, index-aligned with `results`; nil when
        # record_history was off, the record failed, or the row was not one it records.
        getter result_flow_ids = [] of Int64?
        # Unique History provenance refs, aligned with `result_flow_ids`. A job may still be
        # running when a peer clears History, so the same job can produce a later row under a
        # reused id; the per-result ref prevents the older result from binding to that row.
        getter result_flow_source_refs = [] of String?
        property history_ref_seq = 0
        property? history_truncated = false
        property recorded_flows = 0
        getter record_history : Symbol
        getter origin : Fuzz::Origin
        getter? http2 : Bool
        getter? http3 : Bool

        # The run's engine, for the queries that are safe to ask while it is live (the macro's
        # tally, `fuzz_status`).
        getter engine : Fuzz::Engine

        def initialize(id : String, @total : Int64?, @engine : Fuzz::Engine,
                       @record_history : Symbol, @origin : Fuzz::Origin, @http2 : Bool,
                       audit : JobAudit, db_path : String? = nil, @http3 : Bool = false)
          super(id, audit, db_path)
        end

        private def halt : Nil
          @engine.stop
        end

        # `fz_N` restarts at 1 in every `gori mcp` process, so a bare `fz_1:1` recorded by
        # ANOTHER server on this project (or before a switch_project) matched this job's ref, and
        # `fuzz_results` credited that process's flow to this job. The per-process nonce is what
        # makes the ref this job's alone.
        HISTORY_REF_NONCE = Random::Secure.hex(3)

        def next_history_source_ref : String
          @history_ref_seq += 1
          "#{@id}@#{HISTORY_REF_NONCE}:#{@history_ref_seq}"
        end
      end

      # A background param-mining run, polled by mine_status / mine_results. Like FuzzJob,
      # only the runner fiber mutates these (single-threaded → no lock). Issues are capped at
      # MINE_MAX_STORED.
      class MineJob < Job
        # `status`: :running | :done | :budget_exhausted | :stopped | :error (see FuzzJob).

        property names_done = 0_i64
        property names_untested = 0_i64
        property sent = 0_i64
        property found = 0
        property errors = 0_i64
        # nil until the run has sampled a baseline: a run that never got that far (refused,
        # stopped first, still calibrating) has no stability to report.
        property baseline_stable : Bool? = nil
        # The baseline's own sentence about anything that DOWNGRADES this run's findings: the
        # status varied, the endpoint echoes any input, a location had to be muted, or it never
        # answered at all (see `Miner::Baseline::Report#warning`).
        property baseline_warning : String? = nil
        # The calibration note — informational, never a downgrade (see `Miner::BaselineEvent`).
        property baseline_note : String? = nil
        getter results = [] of Miner::Finding
        # The run's engine. Exposed for its PURE reporting queries (`skipped_names` /
        # `present_names` / `candidate_names`), which are derived from the loaded wordlist, the
        # base request and the config's locations — so they are safe to read from the status
        # fiber while the run is live.
        getter engine

        def initialize(id : String, @engine : Miner::Engine, audit : JobAudit,
                       db_path : String? = nil)
          super(id, audit, db_path)
        end

        # The name count, the denominator. The engine's own, which grows once, by the names the page
        # uses itself: a copy would not agree with `skipped_names` beside it.
        def total : Int64
          @engine.total_names
        end

        private def halt : Nil
          @engine.stop
        end
      end

      # An async token-collection run tracked for the sequence_* tools. Collected tokens
      # are kept in-memory ONLY to compute the randomness report — they are secrets and are
      # never returned over the wire (sequence_results exposes the report, not the tokens).
      class SequenceJob < Job
        getter goal : Int32
        # `status`: :running | :done | :budget_exhausted | :stopped | :error (see FuzzJob). Here
        # :budget_exhausted means the collection ended UNDER `goal`, so the randomness report
        # rests on a shorter sample than the caller asked for — which is not a fact a verdict
        # of WEAK or CRITICAL carries on its own face.

        property collected = 0
        property sent = 0
        # Requests actually put on the wire — `Sequencer::Engine#wire_requests`, the same
        # `backend.sent + extra_requests` sum `FuzzJob#requests` carries. `sent` above counts
        # collection ATTEMPTS, and a retry or a pool re-send charges only this one, so with
        # `retries` (up to 1000 here) the two diverge by a wide margin and only this one
        # answers "how much load did the run put on the target". (The BUDGET is a third
        # number: `max_requests` and SEQUENCE_MAX_REQUESTS are enforced against
        # `CappedBackend#sent`, which counts calls.) It was collected by the engine, carried
        # on every event, and dropped at the drain.
        property requests = 0_i64
        property errors = 0
        getter tokens = [] of String
        # The run's engine, for what it reports about its own requests (`unresolved_bind`).
        getter engine : Sequencer::Engine

        def initialize(id : String, @goal : Int32, @engine : Sequencer::Engine, audit : JobAudit,
                       db_path : String? = nil)
          super(id, audit, db_path)
        end

        # Kept until another token arrives: every `sequence_results` poll carries the report, and
        # a finished job's never changes.
        def report : Sequencer::Stats::Report
          held = @report
          return held if held && @report_tokens == @tokens.size
          @report_tokens = @tokens.size
          @report = Sequencer::Stats.analyze(@tokens)
        end

        @report : Sequencer::Stats::Report?
        @report_tokens = 0

        private def halt : Nil
          @engine.stop
        end
      end

      # An async access-control run tracked for the authorize_* tools.
      #
      # Unlike its four siblings this job holds a `Plan` rather than an engine: the Authorize
      # seam's `Plan#run` IS the send loop (it polls `stop` between requests and hands the same
      # proc to the engine so it is polled between identities too), so the fiber has nothing to
      # drive but the accumulation below. `stop` is therefore a FLAG this job owns rather than
      # a call into an engine — the plan is a struct and the loop reads the proc.
      class AuthorizeJob < Job
        getter plan : Authorize::Plan
        # `status`: :running | :done | :stopped | :error.

        # Requests whose FULL identity set was replayed. A request the stop cut short mid-set
        # yields no Target at all (see `Authorize::Engine#run`), so it is never counted here —
        # claiming "enforced" from identities that were never sent is worse than a false
        # positive.
        property replayed = 0
        property sent = 0 # individual requests (one per identity per replayed request)
        property errors = 0
        # Sends the outbound gate refused before the socket (Sandbox / an EXCLUDE rule).
        property blocked = 0_i64
        property blocked_reason : String? = nil
        # Requests where NOTHING reached the origin. Tracked because a run that was entirely
        # refused otherwise reports as "no identity matched the baseline" — a clean bill of
        # health for traffic that never left.
        property fully_blocked = 0
        # Requests that reached the socket and got NOTHING back — every non-baseline
        # identity's send failed (DNS, TLS, refused, timeout). Tracked for the same reason
        # `fully_blocked` is, one door over: with no bypass and no review to count, a job made
        # of these reported `enforced`, which is a clean bill of health for a host gori could
        # not reach. See `Authorize::Target#unanswered?`.
        property unanswered = 0
        property unanswered_reason : String? = nil
        # The `unanswered` requests whose baseline DID answer (`Target#baseline_only_answered?`).
        property baseline_only_answered = 0
        # Identity sends that failed on a request where another identity's did not, so no other
        # count holds them.
        property untried = 0
        # Requests whose BASELINE was itself refused (4xx/5xx, or sent to sign in). Nothing on such a request can
        # be judged — `Judge.verdict` demotes every comparison against a denied baseline to
        # `review` — so these contribute to neither count below, and a job made only of them
        # reads `review` with no reason attached. Tracked for the same reason `unanswered` is:
        # the cause is usually one stale credential, and it is fixable once the caller is told.
        property baseline_denied = 0
        # Non-baseline identities served the same response as the baseline: the finding.
        property bypasses = 0
        property reviews = 0
        # Identities not sent for a request because they change nothing in it.
        property untested = 0
        getter signed_out : Authorize::SignedOut { Authorize::SignedOut.new(@plan.identities) }
        # Flows that RAISED before any send — a stored h2 pseudo-header head is the reachable
        # one. Counted and named per flow rather than failing the job: one unreplayable
        # capture in a fifty-flow selection is not a reason to throw away the other
        # forty-nine, and a caller still has to be able to tell that its selection shrank.
        property failed = 0
        getter failures = [] of {Int64, String, String}
        getter results = [] of Authorize::Target
        # Every request with a bypass, past AUTHORIZE_MAX_STORED too: `bypasses` is promised
        # complete, and the stored-rows cap silently dropped the ones after it. Bounded by the
        # send cap like the job itself, and head-only like `results`.
        getter bypassed = [] of Authorize::Target
        property? stop_requested = false

        def initialize(id : String, @plan : Authorize::Plan, audit : JobAudit,
                       db_path : String? = nil)
          super(id, audit, db_path)
        end

        private def halt : Nil
          @stop_requested = true
        end
      end

      # An async discover (spider + directory brute-force) run tracked for the discover_* tools.
      class DiscoverJob < Job
        # `status`: :running | :done | :stopped | :error.

        property found = 0
        property sent = 0_i64
        property errors = 0_i64
        property queued = 0
        property stats : Discover::RunStats? = nil
        getter results = [] of Discover::Finding
        # Findings waiting to be written as flows. The TUI has always batched these
        # (`DiscoverController#queue_persist`); MCP wrote one transaction per finding, and
        # every one of those blocks the drain fiber on the store writer's reply — which
        # back-pressures the engine's 256-slot event channel and stalls every crawl worker.
        getter persist_buf = [] of {Store::CapturedRequest, Store::CapturedResponse?}
        property persist_at : Time::Instant = Time.instant # last flush; see DISCOVER_PERSIST_INTERVAL
        # Findings whose flow rows were NOT written — a flush the writer rolled back (a peer
        # holding the writer slot), a closing store, or a project switched under the job. The
        # finding is still in `results`; the row it names does not exist. Reported on
        # `discover_status` / `discover_results` as `unsaved_flows`, because a caller that
        # reads a finding here and then `get_flow`s it has no other way to tell "not yet
        # flushed" from "never will be".
        property unsaved = 0
        # The `results` index each `persist_buf` entry belongs to, in buffer order — nil for a
        # finding past DISCOVER_MAX_STORED, which is persisted but has no row to carry an id.
        # With `flow_ids`, what lets `discover_results` hand an agent the `flow_id` its
        # `requires: get_flow` promises.
        getter persist_owners = [] of Int32?
        # `results` index → flow id, filled as each batch commits.
        getter flow_ids = {} of Int32 => Int64

        # Nil once the run ends: a retained job keeps its results, and only `halt` reads the
        # engine (frontier, seen sets, clusters), which is a no-op on a finished crawl.
        @engine : Discover::Engine?

        def initialize(id : String, engine : Discover::Engine, audit : JobAudit,
                       db_path : String? = nil)
          @engine = engine
          super(id, audit, db_path)
        end

        def release_engine : Nil
          @engine = nil
        end

        private def halt : Nil
          @engine.try(&.stop)
        end
      end

      # A persistent WebSocket session (#1630). Unlike its five siblings there is no runner
      # fiber: the session owns its OWN reader, so `status` is read off the socket rather than
      # landed by `finalize_job`, and `finalized` is set true at birth.
      class WsSessionJob < Job
        getter session : Repeater::WsSession
        getter repeater_id : Int64
        # The open was `verbatim`: later TEXT messages skip `Env.expand` too (the session's
        # sender already skips the binding pass under the same flag).
        getter? verbatim : Bool

        def initialize(id : String, audit : JobAudit, db_path : String?, @session, @repeater_id, @verbatim)
          super(id, audit, db_path)
          self.finalized = true
        end

        # :running while the socket is open; :stopped once a stop was asked, else :done when
        # the server or the network ended it. Read off the session, so a server-side CLOSE
        # between polls shows without a poller fiber to land it.
        def status : Symbol
          if @status == :running && (stop_requested_at_ms || @session.closed?)
            @status = stop_requested_at_ms ? :stopped : :done
            # The moment the socket ended (`WsSession#closed_at`), not when a poll first saw
            # it — a `get_job` right after a peer close reports the real end time, not now.
            @ended_at_ms ||= @session.closed_at.try(&.to_unix_ms) || Time.utc.to_unix_ms
          end
          @status
        end

        # `WsSession#close` BLOCKS for its CLOSE grace, so it never runs on the MCP worker.
        private def halt : Nil
          session = @session
          spawn(name: "gori-mcp-ws-close") { session.close }
        end
      end

      # A synchronous tool's run under `background:true` (`run_or_background`, tools/jobs.cr).
      class BackgroundJob < Job
        getter tool : String
        # The synchronous call's own Result, set when the run ends.
        property result : Result? = nil

        def initialize(id : String, @tool : String, audit : JobAudit, db_path : String?)
          super(id, audit, db_path)
        end

        def stop_requested? : Bool
          !stop_requested_at_ms.nil?
        end

        # Nothing to signal: the run polls `stop_requested?`.
        private def halt : Nil
        end
      end

      # Second spellings of one argument, per tool: alias → the name the handler reads (#1393).
      #
      # The same object is `flow_id` on nine tools and `id` on get_flow/delete_flow; a repeater
      # is `repeater_id` on send_request/fuzz_start and `id` on the repeater tools; toggles say
      # `enabled` everywhere but intercept_toggle. An agent generalising from the tool it used
      # last spent a turn on INVALID_ARGUMENT every time. Renaming would break every caller that
      # learned the current names, so both are accepted — from ONE table, which `tool` reads to
      # advertise the alias (every schema is `additionalProperties:false`, so an alias the
      # schema did not name would be refused client-side) and `call` reads to fold it into the
      # real name before dispatch, so no handler knows aliases exist.
      #
      # An aliased argument is not `required` in the schema: JSON Schema cannot say "one of
      # these two" at the top level in the subset MCP clients accept, and a `required: ["id"]`
      # would make a validating client reject `{flow_id: 7}`. The description says "Requires one
      # of" both spellings instead (`tool`), and `call` refuses the call with neither
      # (`missing_aliased`), naming both.
      ARG_ALIASES = {
        "get_flow"             => {"flow_id" => "id"},
        "delete_flow"          => {"flow_id" => "id"},
        "get_repeater_context" => {"repeater_id" => "id"},
        "update_repeater"      => {"repeater_id" => "id"},
        "delete_repeater"      => {"repeater_id" => "id"},
        "move_repeater"        => {"repeater_id" => "id"},
        "minimize_repeater"    => {"id" => "repeater_id"},
        "intercept_toggle"     => {"enabled" => "enable"},
        # The names replies and sibling tools give these objects: `run_retest` answers `step_id`,
        # `add_retest_step` takes `issue_id`, a send's `skipped_rules` names a `rule_id`.
        "get_issue"          => {"issue_id" => "id"},
        "update_issue"       => {"issue_id" => "id"},
        "delete_issue"       => {"issue_id" => "id"},
        "update_retest_step" => {"step_id" => "id"},
        "move_retest_step"   => {"step_id" => "id"},
        "remove_retest_step" => {"step_id" => "id"},
        "get_note"           => {"note_id" => "id"},
        "update_note"        => {"note_id" => "id"},
        "append_note"        => {"note_id" => "id"},
        "delete_note"        => {"note_id" => "id"},
        "update_rule"        => {"rule_id" => "id"},
        "set_rule_enabled"   => {"rule_id" => "id"},
        "delete_rule"        => {"rule_id" => "id"},
        "update_scope_rule"  => {"rule_id" => "id"},
        "delete_scope_rule"  => {"rule_id" => "id"},
      }

      # Each `update_*` tool's SELECTOR arguments: the ones that pick the row rather than change
      # it. A call that gives nothing else is refused by `nothing_to_change` before dispatch.
      # The tools used to disagree on that call — some refused, update_rule/update_extract_rule
      # rewrote the row and answered `updated:true`, others answered ok — and `gori run
      # repeater update` refuses it. A guard spec holds every advertised `update_*` tool to an
      # entry here.
      UPDATE_SELECTORS = {
        "update_color_rule"    => {"id", "scope"},
        "update_custom_color"  => {"name"},
        "update_extract_rule"  => {"id"},
        "update_host_override" => {"id"},
        "update_issue"         => {"id"},
        "update_note"          => {"id", "if_revision"},
        "update_oast_provider" => {"id"},
        "update_probe_rule"    => {"id"},
        "update_repeater"      => {"id"},
        "update_repeaters"     => {"ids"},
        "update_retest_step"   => {"id"},
        "update_rule"          => {"id", "scope"},
        "update_scope_rule"    => {"id"},
        "update_session_slot"  => {"name"},
        "update_steps"         => {"id"},
        "update_view"          => {"name", "scope"},
      }

      # The fields a blank value leaves as they are, for the tools where nothing is cleared by a
      # JSON null either. A client that fills every property it was shown sends "" for a kind or
      # a colour, so a blank one beside a real change is ignored; alone it changes nothing, and
      # used to be answered as a success. A blank title or pattern is the handler's to refuse.
      BLANK_KEEPS = {
        "update_color_rule"    => {"color", "style"},
        "update_extract_rule"  => {"kind"},
        "update_oast_provider" => {"name", "kind", "host"},
        "update_probe_rule"    => {"side", "region", "match_kind", "severity"},
        "update_rule"          => {"target", "part", "op", "match"},
        "update_scope_rule"    => {"kind", "match_type"},
      }

      # The refusal for an `update_*` call that names only its row, or nil. Run on the
      # alias-folded arguments. Any other key counts as a change, JSON null included, on a tool
      # `BLANK_KEEPS` does not list: update_issue's `flow_id: null` clears the link.
      private def nothing_to_change(name : String, h : Hash(String, JSON::Any)) : Result?
        return nil unless selectors = UPDATE_SELECTORS[name]?
        # No row named at all is the handler's "missing required" refusal, not this one.
        return nil unless h.has_key?(selectors.first)
        keeps = BLANK_KEEPS[name]?
        return nil if h.any? { |k, v| !selectors.includes?(k) && !k.starts_with?('_') && !keeps_field?(keeps, k, v) }
        nothing_to_change_refusal(name)
      end

      # Does `value` leave field `key` as it is? `keeps` is the tool's `BLANK_KEEPS` entry.
      private def keeps_field?(keeps, key : String, value : JSON::Any) : Bool
        return false unless keeps
        value.raw.nil? || (keeps.includes?(key) && !!value.as_s?.try(&.blank?))
      end

      # The refusal itself, also returned by a handler whose given fields all resolved to
      # "leave unchanged" (update_issue `{id, title: null}`), so both calls read the same.
      private def nothing_to_change_refusal(name : String) : Result?
        return nil unless selectors = UPDATE_SELECTORS[name]?
        aliases = ARG_ALIASES[name]?
        declared = declared_args[name]? || return nil
        fields = declared.reject { |k| selectors.includes?(k) || aliases.try(&.has_key?(k)) }
        # "the fields it takes", not "at least one of": update_host_override needs host AND ip.
        err("nothing to change — this call sets no field; the fields it takes: #{fields.join(", ")}",
          "INVALID_ARGUMENT", field: fields.size == 1 ? fields.first : nil)
      end

      # Fold each alias the call used into its real name, or the refusal for a call that spelled
      # both with different values. A JSON null is absent, as everywhere else here; equal values
      # under both names are one argument said twice, not a conflict.
      private def resolve_aliases(name : String, h : Hash(String, JSON::Any)) : Hash(String, JSON::Any) | Result
        return h unless aliases = ARG_ALIASES[name]?
        folded = h
        aliases.each do |alias_name, canonical|
          next unless h.has_key?(alias_name)
          folded = folded.dup if folded.same?(h)
          value = folded.delete(alias_name)
          # Absent, too, when it names nothing ("", [], {}): a client that fills every property
          # it was shown sends those beside the spelling it means (see `describes?`).
          next unless value && describes_value?(value)
          if describes?(folded, canonical)
            next if folded[canonical] == value
            return err("'#{alias_name}' is another name for '#{canonical}' and the call gave them different " \
                       "values (#{value.to_json} vs #{folded[canonical].to_json}) — pass one",
              "INVALID_ARGUMENT", field: alias_name)
          end
          folded[canonical] = value
        end
        folded
      end

      # The refusal for a call that gave an aliased REQUIRED argument under neither name, or nil.
      # `tool` drops such an argument from the schema's `required` (see `ARG_ALIASES`), so this
      # is where "required" is still enforced — and it names both spellings. Recorded as the
      # handler's own refusal is.
      private def missing_aliased(name : String, h : Hash(String, JSON::Any)) : Result?
        return nil if name == "get_note" # its handler's refusal also names 'current'
        (@aliased_required[name]? || return nil).each do |canonical|
          next if present?(h, canonical)
          alts = ARG_ALIASES[name].select { |_, c| c == canonical }.keys
          missing = err("missing required '#{canonical}' (or #{alts.map { |a| "'#{a}'" }.join(" / ")})",
            "INVALID_ARGUMENT", field: canonical)
          log_agent_action(name, missing) if @allow_actions && agent_action?(name, h)
          return missing
        end
        nil
      end

      # The call's arguments minus the ones a `--tools` profile serves this tool without
      # (`ToolFilter::Profile#withheld`), or the refusal for a call that SET one. Ahead of `unknown_args`, which would
      # otherwise answer "unknown argument 'active'" about an argument the full catalogue has —
      # the agent needs to hear that the operator narrowed it, and how to lift that. A `false`
      # or null is let through and dropped: it asks for the mode the profile serves anyway,
      # and a client that fills every property it once saw should not be refused for it.
      private def strip_withheld(name : String, h : Hash(String, JSON::Any)) : Hash(String, JSON::Any) | Result
        return h unless (f = @tool_filter) && (withheld = f.withheld_args(name))
        return h unless h.keys.any? { |k| withheld.includes?(k) }
        set = h.keys.find { |k| withheld.includes?(k) && !h[k].raw.nil? && bool_value(h[k]) != false }
        if set
          return err("'#{set}' is not served here: this server was started with #{f.flags}, " \
                     "whose profile serves #{name} without #{withheld.to_a.sort.join(", ")}. Restart with " \
                     "#{name} named in --tools to serve it whole.", "TOOL_DISABLED", field: set)
        end
        h.reject { |k, _| withheld.includes?(k) }
      end

      # Argument names a call passed that the tool does not declare.
      #
      # Silently ignoring these was not neutral: a mistyped `verbatm:true` left `verbatim`
      # off, so gori promoted a bare LF to CRLF and answered `isError:false` — the caller
      # measured a target's handling of a request it never sent. `add_scope_rule{"match":…}`
      # stored the default `host` type and reported success. For an AI-driven surface, where
      # the caller cannot see the wire, a typo has to be an error.
      #
      # Keys starting with `_` are exempt: `_meta` is JSON-RPC's own envelope extension and
      # some clients attach it to every call. The exemption is not in the advertised schema
      # (see `tool`, #1140) — being more permissive than what was promised is the direction
      # that cannot surprise a caller, and it keeps those clients working.
      private def unknown_args(name : String, h) : Array(String)?
        allowed = declared_args[name]?
        return nil unless allowed
        h.keys.reject { |k| allowed.includes?(k) || k.starts_with?('_') }
      end

      # The refusal for a real tool this server was started without, or nil when `name` is
      # either advertised or not a tool at all (`dispatch_tool` answers the latter).
      private def filtered_out(name : String) : Result?
        f = @tool_filter
        return nil unless f
        return nil if f.allows?(name) || !TOOL_NAMES.includes?(name)
        err("tool '#{name}' is not served by this gori MCP server: it was started with " \
            "#{f.flags}, which advertises #{served_count} of #{TOOL_NAMES.size} tools. " \
            "Everything available is in tools/list.", "UNKNOWN_TOOL")
      end

      # A call can arrive before tools/list. Build the whole catalogue first,
      # including aliases and withheld arguments, regardless of who asks first.
      private def declared_args : Hash(String, Set(String))
        catalogue_json
        @declared_args
      end

      @declared_args = {} of String => Set(String)
      # tool → the aliased arguments its handler requires, recorded by `tool` as it drops them
      # from the advertised `required` list (see `ARG_ALIASES`).
      @aliased_required = {} of String => Array(String)

      # The server's filters and permissions are fixed at startup. Keep only the
      # tools array here, local to this instance. Protocol hints and request IDs
      # still belong to the individual response.
      @catalogue_json : String?

      def catalogue_json : String
        # Both the full and read-only catalogues average just over 1 KiB
        # per entry. Size the first buffer to the visible tools only.
        @catalogue_json ||= String.build(2 + 1152 * served_count) do |io|
          JSON.build(io) { |j| emit_catalogue(j) }
        end
      end

      def list(j : JSON::Builder) : Nil
        j.raw(catalogue_json)
      end

      # Emits the tools/list array. Every schema lives in its own domain file next to the
      # handler it describes (`tools/*.cr`, one `list_*_tools` each) — this method is only
      # the running order. It used to hold all 131 declarations inline, at which point it
      # was a 1,300-line method and the single biggest merge-conflict surface in the tree.
      private def emit_catalogue(j : JSON::Builder) : Nil
        j.array do
          list_flows_tools j
          list_intercept_tools j
          list_ql_tools j
          list_compare_tools j
          list_diff_tools j
          list_sitemap_tools j
          list_js_refs_tools j
          list_issues_tools j
          list_probe_tools j
          list_dom_tools j
          list_oast_providers_tools j
          list_oast_sessions_tools j
          list_links_tools j
          list_evidence_tools j
          list_retest_tools j
          list_steps_tools j
          list_context_tools j
          list_env_tools j
          list_host_overrides_tools j
          list_session_slots_tools j
          list_notes_tools j
          list_wordlists_tools j
          list_decode_tools j
          list_cookie_tools j
          list_sequence_tools j
          list_rules_tools j
          list_color_rules_tools j
          list_saved_views_tools j
          list_projects_tools j
          list_project_archive_tools j
          list_scope_tools j
          list_import_tools j
          list_send_tools j
          list_repeater_tools j
          list_minimize_tools j
          list_fuzz_run_tools j
          list_fuzz_tools j
          list_mine_tools j
          list_discover_tools j
          list_grpc_tools j
          list_graphql_tools j
          list_authorize_tools j
          list_cache_deception_tools j
          list_cache_poisoning_tools j
          list_jobs_tools j
          list_ws_session_tools j
        end
      end

      # Dispatches a tools/call by name. Any store/repeater exception is converted to
      # an is_error Result so one bad call never tears down the server loop.
      #
      # `cancelled` is the ONE seam for `notifications/cancelled` (#1103): a predicate the
      # transport builds over the JSON-RPC id, held here for the life of this call and read
      # by the long tools through `cancel_signal` / `cancelled?`, or by the one-shot send
      # engines while they own a socket. It is an argument to THIS
      # method and to nothing else — a cancel token threaded through 179 handlers would be a
      # parameter 176 of them ignore. A caller with no cancellation channel (`gori run`, a
      # spec) passes nothing and every tool behaves exactly as before.
      #
      # WHICH TOOLS STOP, and why the rest do not:
      #
      #   probe_scan        yes — polled between flows and between repeater tabs. The only
      #                     tool whose runaway cost lands on a THIRD PARTY (up to
      #                     PROBE_ACTIVE_MAX_FLOWS flows of real active probes).
      #   minimize_repeater yes — `Minimize::Stop` polls it before every send, and `apply` is
      #                     additionally refused after a cancel (see the tool).
      #   run_retest        yes — `Retest::Engine` polls it before every step; the steps that
      #                     did run keep their History rows (P7: record the wire).
      #   run_steps         yes — `Steps::Engine` polls it before every request; the answers
      #                     that did come are kept as the run, with why it stopped.
      #   timing_requests   yes — `Repeater::Timing.run` polls it between pairs; up to
      #                     MAX_ITERATIONS pairs of real requests to the target.
      #   jwt_crack         yes — `SecretCrack.search` polls it between candidates, after
      #                     yielding every 4,096 candidates or 10 ms. The cost is local.
      #   cookie_crack      yes — each format passes it to the same `SecretCrack.search` loop.
      #   send_request /    yes — the one-shot send engines close their owned socket when the
      #   send_websocket    predicate fires, so a silent origin cannot pin the serial worker.
      #   fuzz/mine/        NO, by design. They return a `job_id` immediately and are stopped
      #   discover/         with `stop_job` — cancelling the *call* that started one would
      #   sequence/         suppress the id and leave the job running, which is the opposite
      #   authorize _start  of what the client asked for. The same holds for race_requests,
      #                     timing_requests and minimize_repeater under `background:true`:
      #                     their run polls the job's `stop_job` in place of this predicate.
      def call(name : String, args : JSON::Any, cancelled : Proc(Bool)? = nil,
               buffered_notes : Array(PendingNote)? = nil) : Result
        @cancelled = cancelled
        @calling = name
        @buffered_message_ids = buffered_message_ids(buffered_notes) if buffered_notes && name == "operator_messages"
        h = args.as_h? || EMPTY_HASH
        # WHAT the name is, before WHETHER a project is bound. These two answers belong to
        # different layers — `UNKNOWN_TOOL` is a protocol error the transport turns into
        # -32602, `NO_PROJECT` is a tool result the model is meant to act on — and running
        # the project gate first collapsed them: on an unbound server a typo and a tool the
        # `--tools` filter had removed both came back "no project bound; call list_projects
        # …", sending the agent to bind a project so it could retry a call that was never
        # going to exist. A bound server had always classified them correctly (#1142).
        #
        # A tool the filter hid must be REFUSED rather than quietly answered for a second
        # reason: `declared_args` is harvested from `list`, so a hidden tool has no declared
        # arg set, `unknown_args` returns nil, and dispatch would run it with every argument
        # unchecked — a tool absent from tools/list but fully live underneath.
        if hidden = filtered_out(name)
          return hidden
        end
        if feat = disabled_feature(name)
          return feature_disabled(name, feat)
        end
        # Refused like `--read-only` refuses, and for the same reason it is refused rather
        # than answered: the tool is out of `tools/list`, so `declared_args` has no entry for
        # it and dispatch would run it with every argument unchecked.
        if key = call_denied_permission(name, h)
          return permission_denied(name, key)
        end
        unless TOOL_NAMES.includes?(name)
          return err("unknown tool: #{name}", "UNKNOWN_TOOL")
        end
        if unbound? && !UNBOUND_SAFE.includes?(name)
          return no_project
        end
        # R2-3: pick up a mid-session CLI env change before an active tool expands
        # `$KEY`. After the unbound gate (@store is bound for these tools) and before
        # dispatch; runs inside this method's rescue, so a store read error becomes an
        # INTERNAL result rather than crashing the loop.
        refresh_project_env if ENV_REFRESH_TOOLS.includes?(name)
        refresh_global_libraries
        stripped = strip_withheld(name, h)
        return stripped if stripped.is_a?(Result)
        stripped = strip_waiver(name, stripped)
        return stripped if stripped.is_a?(Result)
        h = stripped
        if (bad = unknown_args(name, h)) && !bad.empty?
          message = "unknown argument#{bad.size > 1 ? "s" : ""} for '#{name}': #{bad.join(", ")}. " \
                    "Accepted: #{declared_args[name].to_a.sort.join(", ").presence || "(none)"}"
          if name == "list_issues" && (bad.includes?("status") || bad.includes?("title"))
            message += %(. Put filters inside 'query', e.g. {"query":"status:open"} or {"query":"#{ISSUE_QUERY_EXAMPLE}"}.)
          end
          return err(message, "INVALID_ARGUMENT", field: bad.first)
        end
        # After the unknown-argument check, which is what built `@aliased_required` (it lists
        # the catalogue once, through `declared_args`).
        resolved = resolve_aliases(name, h)
        return resolved if resolved.is_a?(Result)
        h = resolved
        if missing = missing_aliased(name, h)
          return missing
        end
        if unchanged = nothing_to_change(name, h)
          return unchanged
        end
        if conflict = protocol_conflict(h)
          return conflict
        end
        # After every argument check, so a call that could never run puts no card in front of
        # the operator, and on the arguments as they will run.
        if held = approval_gate(name, h)
          return held
        end
        result = begin
          dispatch_tool(name, h) || err("unknown tool: #{name}", "UNKNOWN_TOOL")
        rescue Notes::RevisionConflict
          err("Project or notes changed. Nothing was saved. Do not resend this request. Read the latest notes and use the new revision only if the change is still needed.",
            "REVISION_CONFLICT", field: "if_revision")
        rescue ex : ArgError
          # Answered as the handler's own early return was, so it is classified and recorded
          # as an agent action like one — unlike the blanket `Gori::Error` rescue below.
          err(ex.message || "invalid arguments for '#{name}'", "INVALID_ARGUMENT", field: ex.field)
        end
        result = classify(result)
        log_agent_action(name, result) if @allow_actions && agent_action?(name, h)
        result
      rescue ex : Gori::Error
        result.try(&.operator_note).try { |note| release_operator_note(note) }
        # `Gori::Error` is caller-facing by convention across this codebase — every argument
        # validator (`bool_arg`, `bounded_int_arg`, `base64_str`, the WS frame parser) raises
        # it with a sentence naming the field. Letting the blanket rescue below code it
        # INTERNAL told an agent's error policy "the server is broken, back off / escalate"
        # for a mistake in its own call, and buried the sentence under a `tool error:` prefix
        # that made it read like a crash. The identical class of mistake reported through the
        # typed path (`err(…, "INVALID_ARGUMENT")`) has always come back correctly.
        err(ex.message || "invalid arguments for '#{name}'", "INVALID_ARGUMENT")
      rescue Store::QueryCancelled
        err("request cancelled", "CANCELLED")
      rescue ex
        result.try(&.operator_note).try { |note| release_operator_note(note) }
        Log.warn(exception: ex) { "tool #{name} failed" }
        err("tool error: #{ex.message}", "INTERNAL")
      ensure
        # Never outlives its call. The worker fiber serves one request at a time, so a stale
        # predicate would answer the NEXT tool's poll with a previous caller's cancellation.
        @cancelled = nil
        @calling = nil
        @buffered_message_ids = nil
        @calling_digest = nil
        @call_approved = Set(String).new
        @call_hosts = Set(String).new
      end

      # The cancellation predicate for the call in flight, for an engine that polls one
      # itself (`Probe::Scan`, `Retest::Engine`, `Minimize::Stop`), and the same question as
      # a plain answer for a tool deciding one thing at one point.
      #
      # nil when this surface has no cancellation channel — which is what makes `stop:` a
      # no-op rather than a behaviour change for `gori run` and for every spec that drives
      # `Tools#call` directly.
      private def cancel_signal : Proc(Bool)?
        @cancelled
      end

      private def cancelled? : Bool
        !!@cancelled.try(&.call)
      end

      # Set by `Server#run` once stdin has closed (EOF, or a signal closing it): the client has
      # asked the session to end. A HOLD the client chose (`wait_ms`, `stop_job{wait}`) is cut
      # short, so the shutdown that stops live jobs is not parked behind it while they keep
      # sending — a 30 s `fuzz_status` wait used to keep a fuzz run hitting the target for the
      # whole wait. Work that IS the request (a send, a retest) still runs: a piped client
      # closes stdin right after writing its requests and is owed their answers.
      def shutting_down! : Nil
        @shutting_down = true
      end

      # Whether a hold should end now: the call was cancelled, or the session is ending.
      private def hold_cut? : Bool
        @shutting_down || cancelled?
      end

      # The longest long-poll `wait_ms` (list_history, list_events, operator_messages, the job
      # status and results tools): the server runs one call at a time, so a wait holds every other call
      # behind it — the cap `ws_session_send{wait_ms}` takes, for the same reason.
      LONG_POLL_MAX_WAIT_MS = 30_000_i64

      # How often a long poll re-checks. Flows and operator messages are written by ANOTHER
      # process (the TUI's proxy), so there is no in-process signal to wait on: each slice is
      # one cheap indexed read, and the slice is also how soon a cancel is honoured.
      LONG_POLL_SLICE = 100.milliseconds

      private def wait_ms_arg(h) : Int64
        optional_int_arg(h, "wait_ms").try(&.clamp(0_i64, LONG_POLL_MAX_WAIT_MS)) || 0_i64
      end

      # Sleep a slice, then ask the block; stop once it answers true, `wait_ms` has passed, or
      # the client cancelled the call (or closed the session: `hold_cut?`). Checks only AFTER a sleep, so a caller that just read an
      # empty page does not read it again at once; `wait_ms` 0 returns without sleeping.
      private def long_poll(wait_ms : Int64, & : -> Bool) : Nil
        deadline = Time.instant + wait_ms.milliseconds
        until hold_cut?
          left = deadline - Time.instant
          break if left <= Time::Span.zero
          sleep(left < LONG_POLL_SLICE ? left : LONG_POLL_SLICE)
          break if yield
        end
      end

      private def job_wait_prop : JSON::Any
        intprop("hold up to N ms while running, max #{LONG_POLL_MAX_WAIT_MS}")
      end

      # A job status or results read with `wait_ms`: hold it while the job is still running, so
      # a short run is one start and one results call.
      private def wait_for_job(job : Job, h) : Nil
        long_poll(wait_ms_arg(h)) { !job.live? } if job.live?
      end

      # Whether this CALL (not just this tool) is an agent action worth recording. Most are a
      # flat name lookup, but two READ tools have a mode that is not: `probe_scan`'s active:true
      # SENDS real requests and persist:true WRITES findings, and `export_openapi`'s output_path
      # writes a file — the arguments, not the name, decide. Logging every report-only call
      # would bury the ones this exists to surface.
      private def agent_action?(name : String, h) : Bool
        return true if AGENT_ACTION_TOOLS.includes?(name)
        case name
        when "probe_scan"     then bool_arg(h, "active", false) || bool_arg(h, "persist", false)
        when "graphql_schema" then bool_arg(h, "send", false)
        when "export_openapi" then describes?(h, "output_path")
          # A confirmed delete never moves the binding (the served project is refused), so the
          # post-call append lands in the right feed — and it is the most destructive call on
          # this surface. The dry run (the default) changes nothing.
        when "delete_project" then (!bool_arg(h, "dry_run", true) rescue false)
        else                       false
        end
      end

      # #124 — record a completed agent mutation/send into the store event feed so the AI's
      # activity is visible to the human (and tailable via list_events). A failure is logged
      # too (warn) — a scope-blocked or errored send is exactly what an operator wants to see.
      # TOOL_DISABLED attempts are handled separately: an operator-denied MCP permission gets
      # one compact `agent_permission_denied` event, while a read-only server cannot write its
      # store and a denied attempt there stays only in the tool reply.
      # Best-effort: feed logging never breaks the tool call it describes.
      private def log_agent_action(name : String, result : Result) : Nil
        return if result.error_code == "TOOL_DISABLED"
        return unless s = @store
        level = result.is_error ? "warn" : "info"
        outcome = result.is_error ? "failed (#{result.error_code || "error"})" : "ok"
        message = (note = result.event_note) ? "#{name} #{outcome}: #{note}" : "#{name} #{outcome}"
        s.insert_event("agent", "agent_action", level, message, payload: name,
          flow_id: result.event_flow_id, actor: Gori::FlowSource.surface.try(&.token), actor_label: session_label)
      rescue ex
        Log.warn(exception: ex) { "event feed: failed to log agent action #{name}" }
      end

      # One line for the activity row. A title, a filter, or an intercept label can be a
      # document, and the feed is the index, not the document. Control characters collapse
      # so a multi-line title stays one sentence. Empty is absent: `""` is truthy, and
      # `log_agent_action` would then write "tool ok:" with nothing after the colon.
      # Secrets take the same mask the reply uses.
      EVENT_NOTE_MAX = 160

      # `note` replaces a sentence already on the result. `flow_id` is the History row Enter
      # opens, and only when that flow is still there — a missing id toasts "pruned".
      private def with_event(result : Result, note : String?, flow_id : Int64? = nil) : Result
        phrase = event_phrase(note) || result.event_note
        fid = flow_id || result.event_flow_id
        return result if phrase.nil? && fid.nil?
        result.copy_with(event_note: phrase, event_flow_id: fid)
      end

      private def event_phrase(note : String?) : String?
        return nil unless note
        collapsed = Env.mask_secrets(note).scrub.gsub(/(?:[[:cntrl:]]|\x{2028}|\x{2029})+/, " ").strip
        return nil if collapsed.empty?
        collapsed.size > EVENT_NOTE_MAX ? collapsed[0, EVENT_NOTE_MAX] : collapsed
      end

      # The first few ids of a bulk write, then a count, so the row names the objects
      # without listing a hundred of them.
      private def feed_ids(ids : Array(Int64)) : String
        return "" if ids.empty?
        shown = ids.size > 6 ? ids[0, 6] : ids
        more = ids.size - shown.size
        list = shown.join(", ")
        more > 0 ? "#{list}, … (#{ids.size})" : list
      end

      # Guarantees every error Result carries a stable `error_code`. Explicitly
      # coded errors (and all success results) pass through untouched; an uncoded
      # plain-message error defaults to INVALID_ARGUMENT — the residual bucket is
      # argument validation ("missing required 'x'", "invalid 'x'", …). A JSON
      # object payload (send_request / send_websocket carry their own `error` /
      # `error_kind`) is left uncoded so its envelope is surfaced verbatim.
      private def classify(r : Result) : Result
        return r unless r.is_error && r.error_code.nil?
        return r if r.text.starts_with?('{')
        r.copy_with(error_code: "INVALID_ARGUMENT")
      end

      # Read-only tools (always exposed). nil when `name` isn't one of them.
      # --- OAST (out-of-band) tools ------------------------------------------
      @[Tool("oast_presets", unbound: true, feature: "oast")]
      private def oast_presets_tool : Result
        presets = Oast::Presets.all.map { |p| {type: p.kind.label, name: p.name, host: p.host} }
        items_result(presets.to_json)
      end

      # The saved provider `provider_id` names, nil when the caller did not name one, or the
      # refusal. A DISABLED provider is refused rather than used: the operator turned it off,
      # and an agent quietly registering against it would put callbacks on a server they
      # believed was out of the engagement.
      private def saved_oast_provider(h) : (Oast::ProviderConfig | Result)?
        key = str(h, "provider_id").try(&.strip).presence
        return nil unless key
        if str(h, "server").try(&.strip).presence || str(h, "token").try(&.strip).presence
          return err("pass either 'provider_id' (a saved provider supplies host and token) " \
                     "or an ad-hoc 'server'/'token' — not both",
            "INVALID_ARGUMENT", field: "provider_id")
        end
        if unbound?
          return err("'provider_id' names a SAVED provider, which needs a bound project — " \
                     "switch_project first, or pass provider/server/token inline",
            "NO_PROJECT", field: "provider_id")
        end
        configs = Oast.provider_configs(store)
        found = configs.find { |c| c.key == key }
        unless found
          known = configs.map { |c| "#{c.key} (#{c.name})" }
          return not_found("no saved OAST provider #{key.inspect} — " \
                           "#{known.empty? ? "none are configured; see create_oast_provider" : "known: #{known.join(", ")}"}")
        end
        unless found.enabled
          return err("saved OAST provider #{key.inspect} (#{found.name}) is DISABLED — " \
                     "enable it with set_oast_provider_enabled, or pass server/token inline",
            "INVALID_ARGUMENT", field: "provider_id")
        end
        found
      end

      @[Tool("oast_start", gated: true, agent_action: true, unbound: true,
        requires: ["oast_poll", "oast_payload", "oast_stop", "oast_resume", "list_oast_providers", "list_oast_sessions"], permission: "send", feature: "oast")]
      private def oast_start(h) : Result
        # A SAVED provider, by the id list_oast_providers prints. The provider CRUD tools next
        # door exist so an operator can configure a private collaborator once — and until this
        # branch, `oast_start` could not consume one: the agent had to copy the host and token
        # back inline on every call, and the token comes back [REDACTED], so a token-bearing
        # provider was unreachable from MCP at all. `list_oast_providers`' own comment already
        # claimed this was solved ("without them the only way ... was to re-supply its host and
        # token inline every time").
        saved = saved_oast_provider(h)
        return saved if saved.is_a?(Result)
        target = oast_start_target(h, saved)
        return target if target.is_a?(Result)
        kind, host, token = target
        # PERSIST the registration as an `oast_sessions` row, which is what turns an ad-hoc
        # handle into a project listener. Opt-in, because it changes what `oast_stop` means:
        # a persisted session is stopped, never deregistered (its payloads are planted out in
        # the world), so the registration outlives this process until `oast_release`.
        persist = bool_arg(h, "persist", false)
        if persist && unbound?
          return err("'persist' writes an oast_sessions row, which needs a bound project — " \
                     "switch_project first, or drop persist for an ad-hoc listener",
            "NO_PROJECT", field: "persist")
        end
        # Bound the number of live sessions: each holds an Oast::Http (socket) for the
        # process life until oast_stop, so an agent that never stops them would leak.
        if @oast_mcp.size >= MAX_OAST_SESSIONS
          return Result.new("too many active OAST sessions (#{@oast_mcp.size}/#{MAX_OAST_SESSIONS}); call oast_stop on one before starting another", is_error: true)
        end
        prov = Oast::Provider.build(kind, host, token)
        http = Oast::HttpClient.new
        session = prov.register(http)
        row = persist ? persist_oast_session(session, saved) : nil
        # Unpredictable session id: a sequential "oast-N" is trivially guessable, so
        # a co-tenant sharing this process could poll another agent's out-of-band
        # callbacks. Secure-random hex removes the guessing surface (mirrors the
        # delete_project confirmation tokens).
        sid = "oast_#{Random::Secure.hex(8)}"
        @oast_mcp[sid] = OastMcpSession.new(prov, session, http, kind.label, row)
        payload = prov.generate_payload(session)
        Result.new({session_id: sid, store_session_id: row, provider: kind.label,
                    provider_id: saved.try(&.key), server: host, payload_url: payload,
                    registration: row ? "kept until oast_release" : "dies with this process",
                    # Say it when `persist` was asked for and did NOT happen (a busy or
                    # unwritable store). The listener is live either way, so this is not an
                    # error — but a caller that reads only `session_id` would go on believing
                    # it had a project session, and out-of-band probe rules would keep finding
                    # nothing to mint against.
                    persist_warning: (persist && row.nil?) ? "the session could NOT be saved (store busy or unwritable) — this handle is ad-hoc, and probe_scan's out-of-band rules still have nothing to mint against" : nil}.to_json)
      rescue ex
        # A remote call that failed, not an argument that was wrong. Uncoded, `classify` files
        # every plain-message error under INVALID_ARGUMENT with `retryable:false` — so a DNS
        # blip on the interactsh host told the caller's error policy "your arguments are wrong,
        # do not retry". `send_request` has always answered a transport failure with
        # NETWORK_ERROR + retryable (see `Tools.send_error_code`); this is the same fact.
        err("OAST register failed: #{ex.message}", "NETWORK_ERROR", retryable: true)
      end

      # Where `oast_start` should register: the {kind, host, token} triple, from the SAVED
      # provider when one was named and from the ad-hoc arguments otherwise. Split out of
      # `oast_start` so the register + persist + handle sequence there reads as one path
      # rather than as a preamble of argument branches.
      private def oast_start_target(h, saved : Oast::ProviderConfig?) : {Oast::ProviderKind, String, String?} | Result
        if saved
          kind = Oast::ProviderKind.parse?(saved.kind)
          return err("saved provider #{saved.key.inspect} has an unknown kind #{saved.kind.inspect}",
            "INVALID_ARGUMENT", field: "provider_id") unless kind
          return {kind, saved.host, saved.token}
        end
        provider = str(h, "provider") || "interactsh"
        kind = Oast::ProviderKind.parse?(provider)
        return Result.new("unknown provider '#{provider}'", is_error: true) unless kind
        host = str(h, "server") || Oast::Presets.all.find { |p| p.kind == kind }.try(&.host)
        return Result.new("'server' is required for #{kind.label}", is_error: true) unless host
        if refusal = oast_endpoint_refusal(host, "server")
          return refusal
        end
        {kind, host, str(h, "token")}
      end

      # An OAST endpoint an AGENT named (inline on `oast_start`, or a saved provider's host it
      # writes), refused when the bound project's Sandbox would refuse a send there. `Oast::Http`
      # sits outside the scope gate because its endpoints are OPERATOR configuration; one the
      # agent picked is not, and `oast_poll` hands back what the poll fetched (a custom_http
      # item list, a body snippet in an error), so `server: http://10.0.0.5/api/users` was a
      # read past the Sandbox. Judged by the same Layer-2 `send_block` a hand-authored send
      # gets. A built-in preset's host, and a provider the operator saved, stay reachable.
      private def oast_endpoint_refusal(server : String, field : String) : Result?
        return nil if unbound?
        uri = URI.parse(Oast::Provider.normalize_endpoint(server)) rescue return nil
        # No host to judge is no host to dial: `Oast::HttpClient` refuses it on its own.
        return nil unless host = uri.host.presence
        return nil if Oast::Presets.all.any? { |pr| URI.parse(pr.host).host.try(&.downcase) == host.downcase }
        scheme = uri.scheme.presence || "https"
        port = uri.port || URI.default_port(scheme) || 443
        # Naming a host outside the scope is the waiver, so it is held as one: lifted while
        # "Change scope & sandbox" is on, the operator's to approve in ask, refused when off.
        ob = agent_outbound(Scope.load(store), true)
        sc = ob.check_request(scheme, host, uri.request_target, port)
        return scope_blocked(sc, "OAST #{field}", field: field) if sc.blocked?
        return nil unless why = ob.send_block(scheme, host, uri.request_target, port)
        err("OAST #{field} #{host} is #{why}: with the Sandbox on, an agent may use a built-in preset " \
            "(oast_presets) or a provider the operator saved (provider_id). Ask the operator to save " \
            "this one or turn Sandbox off", "SCOPE_BLOCKED", field: field)
      end

      # Write a fresh registration into `oast_sessions` and stamp it live, returning the row id
      # (nil when the write did not commit — a busy store must not make this handle claim a row
      # that is not there, so it stays ad-hoc and the caller reads `store_session_id: null`).
      #
      # This is the row three things need and none of them could have from MCP before:
      # `Probe::OutOfBand::StoreMinter` mints every blind SSRF/XXE/command-injection/RFI payload
      # against one, so an agent that started a listener still got NO out-of-band probe
      # coverage; `list_oast_sessions` could not show the agent its own listener; and
      # `oast_resume` had nothing to re-open after the server process ended, which for the one
      # workbench whose findings arrive hours later is the case that matters most.
      #
      # `touch_oast_session` immediately, for the same reason `oast_resume` does: the minter
      # picks the most-recently-POLLED session, and this one is about to be polled.
      private def persist_oast_session(session : Oast::Session,
                                       saved : Oast::ProviderConfig?) : Int64?
        # The provider row id, and only when it IS a project row: writing a global provider's
        # hex id there would point the column at an unrelated project row. A global provider is
        # recorded by its key instead (`provider_key`, #1192), and an ad-hoc kind + host as "".
        row = store.insert_oast_session(saved.try(&.project_id), session.kind.label,
          session.server_url, session.correlation_id, session.secret,
          session.private_key_pem, session.token,
          provider_key: Oast::Sessions.recorded_key(saved.try(&.key)))
        return nil if row == 0
        session.id = row
        store.touch_oast_session(row)
        row
      rescue DB::Error | SQLite3::Exception
        nil
      end

      # An OAST handle read: the session, or the refusal that says WHICH mistake was made.
      # A missing `session_id` and a stale one used to answer identically ("unknown or
      # expired session_id"), which told an agent that had simply omitted the argument that
      # its listener had died — the one reading under which the correct move is to abandon a
      # session that is in fact still registered and still collecting callbacks.
      private def oast_session(h, delete : Bool = false) : OastMcpSession | Result
        sid = str(h, "session_id").try(&.strip).presence
        unless sid
          return err("missing required 'session_id' (the id oast_start returned)",
            "INVALID_ARGUMENT", field: "session_id")
        end
        s = delete ? @oast_mcp.delete(sid) : @oast_mcp[sid]?
        return s if s
        live = @oast_mcp.keys
        err("unknown or expired session_id #{sid.inspect} — this server holds " \
            "#{live.empty? ? "no live sessions" : "#{live.size} (#{live.join(", ")})"}; " \
            "an ad-hoc oast_start handle dies with the server process, and a persisted one " \
            "is re-opened with oast_resume (see list_oast_sessions)",
          "NOT_FOUND", field: "session_id")
      end

      @[Tool("oast_payload", gated: true, unbound: true, permission: "send", feature: "oast")]
      private def oast_payload(h) : Result
        s = oast_session(h)
        return s if s.is_a?(Result)
        Result.new({session_id: str(h, "session_id"), payload_url: s.provider.generate_payload(s.session)}.to_json)
      end

      @[Tool("oast_poll", gated: true, unbound: true, permission: "send", feature: "oast")]
      private def oast_poll(h) : Result
        s = oast_session(h)
        return s if s.is_a?(Result)
        sid = str(h, "session_id")
        fresh = s.seen.fresh(s.provider.poll(s.http, s.session), &.unique_id)
        # Queued BEFORE anything else can raise: they are marked seen and drained from the
        # provider, so the retryable error below must not be the last anyone hears of them.
        s.pending.concat(fresh.map { |i| oast_callback_json(i, s.kind_label) })
        # A RESUMED handle is a project listener, so its hits are project evidence: persist
        # them and stamp the liveness signal, exactly as the TUI listener does. An ad-hoc
        # oast_start handle has no row to file them under and stays ephemeral.
        if row = s.store_session_id
          store.touch_oast_session(row)
          Oast::Sessions.record_callbacks(store, row, fresh)
        end
        # Under REPLY_ROWS_BUDGET (#1659): a callback's bytes are sized by whoever hit the
        # listener, so the reply carries what fits and the rest stay pending for the next poll.
        parts = fit_rows(s.pending) { |rj, p, _| rj.raw(p) }
        s.pending.shift(parts.size)
        more = !s.pending.empty?
        Result.new(JSON.build do |j|
          j.object do
            j.field "session_id", sid
            j.field "count", parts.size
            j.field("callbacks") { raw_rows(j, parts) }
            emit_cut(j, more)
            j.field "has_more", more
          end
        end)
      rescue ex
        # Transient by construction: a poll is a read the caller is expected to repeat, and the
        # session it names is still live here. See `oast_start`'s rescue for the contract.
        err("OAST poll failed: #{ex.message}", "NETWORK_ERROR", retryable: true)
      end

      # One callback, its raw_request / raw_response held to MAX_TEXT like a flow body and cut
      # on a whole UTF-8 sequence; `*_truncated` says the text is a prefix. A resumed session
      # filed the whole callback in the store before this cut.
      private def oast_callback_json(i : Oast::Interaction, label : String) : String
        req, res = i.raw_request, i.raw_response
        req_cut = req.bytesize > Serialize::MAX_TEXT
        res_cut = !!res && res.bytesize > Serialize::MAX_TEXT
        req = String.new(Serialize.max_text_prefix(req.to_slice)) if req_cut
        res = String.new(Serialize.max_text_prefix(res.to_slice)) if res && res_cut
        JSON.build do |j|
          j.object do
            Oast::Present.interaction(i.copy_with(raw_request: req, raw_response: res), label).each { |k, v| j.field k, v }
            j.field "raw_request_truncated", true if req_cut
            j.field "raw_response_truncated", true if res_cut
          end
        end
      end

      @[Tool("oast_stop", gated: true, agent_action: true, unbound: true, requires: ["oast_release"], permission: "send", feature: "oast")]
      private def oast_stop(h) : Result
        s = oast_session(h, delete: true)
        return s if s.is_a?(Result)
        sid = str(h, "session_id")
        # A RESUMED session is only stopped, never deregistered — the same split the TUI makes
        # between `^X` (stop polling, keep it resumable) and RELEASE. Its payloads are planted
        # out in the world right now, and dropping the server state here would kill them
        # because a poller was closed. `oast_release` is the deliberate teardown.
        if row = s.store_session_id
          return Result.new({stopped: sid, store_session_id: row, registration: "kept"}.to_json)
        end
        s.provider.deregister(s.http, s.session) rescue nil
        Result.new({stopped: sid}.to_json)
      end

      # How long shutdown waits on the providers before exiting with a registration left up.
      OAST_SHUTDOWN_GRACE = 3.seconds

      # At shutdown (`Server#run`): `oast_start` told the agent an ad-hoc registration "dies with
      # this process", and only `oast_stop` ever deregistered one. Best-effort and in parallel,
      # bounded by OAST_SHUTDOWN_GRACE so a provider that does not answer cannot hold the exit.
      # A persisted session is left alone, as `oast_stop` leaves it: `oast_release` ends those.
      def deregister_oast_for_shutdown : Nil
        adhoc = @oast_mcp.values.select(&.store_session_id.nil?)
        @oast_mcp.clear
        return if adhoc.empty?
        done = Channel(Nil).new(adhoc.size) # buffered: a late finisher never blocks
        adhoc.each { |s| spawn_oast_deregister(s, done) }
        deadline = Time.instant + OAST_SHUTDOWN_GRACE
        adhoc.size.times do
          left = deadline - Time.instant
          break if left <= Time::Span.zero
          select
          when done.receive
          when timeout(left)
            break
          end
        end
      end

      private def spawn_oast_deregister(s : OastMcpSession, done : Channel(Nil)) : Nil
        spawn(name: "mcp-oast-deregister") do
          s.provider.deregister(s.http, s.session)
        rescue
          # MUST NOT raise per `Provider#deregister`; a failure leaves it registered, as before.
        ensure
          done.send(nil)
        end
      end

      @[Tool("create_project", read_only: false, unbound: true, permission: "projects")]
      private def create_project_entry(h) : Result
        return create_project(h) if unbound? || @allow_actions
        err("tool disabled (gori mcp --read-only)", "TOOL_DISABLED")
      end

      # Resolve body_mode (none|preview|full) + max_body_bytes into an inlined-body
      # {cap_bytes, omit} pair. none → metadata only; preview → small cap; full → the full
      # MAX_TEXT cap. max_body_bytes tunes the cap (clamped to MAX_TEXT — larger bodies are
      # paged with get_response_body_chunk).
      #
      # With NEITHER argument given the default is full, unless `auto` — a caller that has a
      # chunk source for this body — asks for AUTO_BODY_BYTES instead (`body_auto?`).
      private def body_return_opts(h, auto : Bool = false) : {Int32, Bool} | Result
        # Only a POSITIVE max_body_bytes overrides the cap; 0/negative falls back to
        # the mode default (Crystal treats 0 as truthy, so `max || default` alone
        # wouldn't). Use body_mode:none for a zero-byte, shape-only body.
        raw = optional_int_arg(h, "max_body_bytes").try(&.clamp(0_i64, Serialize::MAX_TEXT.to_i64).to_i)
        max = (raw && raw > 0) ? raw : nil
        mode = str(h, "body_mode").try(&.strip.downcase).presence
        case mode
        when nil       then {max || (auto ? AUTO_BODY_BYTES : Serialize::MAX_TEXT), false}
        when "full"    then {max || Serialize::MAX_TEXT, false}
        when "none"    then {0, true}
        when "preview" then {max || BODY_PREVIEW_BYTES, false}
        else
          # Refused by name, not defaulted. The `else` used to fold every unrecognised value
          # into `full`, which is the WORST of the three to land on by accident: a caller that
          # asked for `none` or a preview and mistyped it got the whole body inlined instead —
          # on this transport, a megabyte into the agent's context for a call whose entire
          # purpose was to keep it out. The sibling `max_body_bytes` on this same line already
          # refuses an unreadable value (see send_request, which hoists this read ABOVE the send
          # for exactly that reason); this is the other half of it.
          # A Result rather than a `raise`: the blanket `Gori::Error` rescue in `call` can only
          # produce `INVALID_ARGUMENT` with NO `field`, and every other refusal added alongside
          # this one names the argument it is about — which is what a machine consumer reads to
          # know what to fix. Both call sites already have to branch on a Result.
          err("invalid 'body_mode' #{mode.inspect} (expected #{BODY_MODES.join(" | ")})",
            "INVALID_ARGUMENT", field: "body_mode")
        end
      end

      # Surface a silently-clamped pagination value: echo the requested offset/limit
      # only when it differed from the effective one, with a warning — so a caller
      # sees that e.g. limit:0 or a negative offset was coerced, not honored. Shared
      # by the object-returning list tools for a consistent pagination contract.
      private def emit_clamp(j : JSON::Builder, req_off : Int64?, offset : Int32,
                             req_lim : Int64?, limit : Int32) : Nil
        off_clamped = !req_off.nil? && req_off != offset.to_i64
        lim_clamped = !req_lim.nil? && req_lim != limit.to_i64
        j.field "requested_offset", req_off if off_clamped
        j.field "requested_limit", req_lim if lim_clamped
        if off_clamped || lim_clamped
          j.field "pagination_warning", "requested pagination was out of range and clamped to valid bounds"
        end
      end

      # Evict the OLDEST terminal (non-:running) jobs from `jobs` so it never grows past
      # MAX_JOBS_RETAINED across a long session. Insertion order (Hash preserves it) is
      # age order, so the first removable entries are the oldest. :running jobs are kept
      # (a fiber still writes them and a poller may still read them) even past the cap.
      # Called by each *_start just before it inserts the new job.
      private def evict_finished_jobs(jobs : Hash(String, T), cap : Int32 = MAX_JOBS_RETAINED) : Nil forall T
        return if jobs.size < cap
        overflow = jobs.size - cap + 1 # +1 to make room for the incoming job
        # Collect victims first, then delete — mutating a Hash mid-iteration is unsafe.
        victims = [] of String
        jobs.each do |key, job|
          break if victims.size >= overflow
          victims << key unless job.live?
        end
        victims.each { |k| jobs.delete(k) }
      end

      # A job's buffered results — and above all the History `flow_id`s recorded alongside
      # them — only mean anything against the project it ran in. `jobs_busy` stops a
      # switch mid-run, but a FINISHED job outlives one, and after the rebind those ids
      # resolve to unrelated rows in the NEW database. Refuse the read instead of handing
      # back evidence pointers that silently changed meaning; the results are kept, so
      # switching back makes them readable again.
      private def job_project_mismatch(job : Job) : Result?
        return nil if job.db_path == @db_path
        err("job #{job.id} ran against a different project (#{job.db_path || "unknown"}); " \
            "switch back to that project to read its results",
          "PROJECT_CHANGED", details: JSON.parse({"job_db_path" => job.db_path, "current_db_path" => @db_path}.to_json))
      end

      # A background job's fiber must never exit with the job still :running — that
      # hangs every poller and permanently trips jobs_busy. Land it terminal.
      private def finalize_job(job : Job) : Nil
        if job.status == :running
          job.status = :error
          job.error_msg ||= "job ended without a terminal event"
        end
        job.ended_at_ms ||= Time.utc.to_unix_ms
        job.finalized = true
      end

      # Terminal status for a finished fuzz/mine/discover job. A non-stopped Done whose
      # processed count fell short of the known candidate `total` means the request
      # budget (max_requests) halted the run early — reported as :budget_exhausted
      # so a partial "0 found" is not read as an exhaustive result. A prior :error
      # is preserved (a generation ErrorEvent then a Done must stay failed).
      #
      # `declared` is for an engine that says so ITSELF rather than letting a consumer derive
      # it. Discover is that engine: it has no stable candidate denominator (`est_total` is a
      # moving estimate of a live crawl), so `Discover::DoneEvent#budget_exhausted` is the
      # authority and MCP must not re-infer the answer. It used to infer `queued > 0`, which
      # misses the half the engine's own predicate exists for — a Calibrate task whose probes
      # were ALL refused consumes no frontier entry, so the frontier drains to empty with real
      # work skipped and the run came back `status:"done", job_complete:true, has_more:false`.
      private def terminal_status(current : Symbol, stopped : Bool, done_count : Int64, total : Int64?,
                                  declared : Bool = false) : Symbol
        return :error if current == :error
        return :stopped if stopped
        return :budget_exhausted if declared
        (total && done_count < total) ? :budget_exhausted : :done
      end

      # Machine reason a terminal job is not a clean :done, else nil.
      private def incomplete_reason(status : Symbol) : String?
        case status
        when :budget_exhausted then "budget_exhausted"
          # A run its own `stop_on` ended is not EXHAUSTIVE — it stopped before checking every
          # candidate — so it names a reason, even though reaching the condition was the goal.
        when :condition_met then "condition_met"
        when :stopped       then "stopped"
        when :error         then "failed"
        else                     nil
        end
      end

      # The run's immutable audit metadata (target + pacing/budget + start/end times)
      # so a fuzz/mine result set is self-describing evidence.
      private def emit_audit(j : JSON::Builder, a : JobAudit, ended_at_ms : Int64?) : Nil
        j.field "audit" do
          j.object do
            # `Serialize.text`, matching what all four `list_jobs` rows already do with this
            # exact value (`tools/jobs.cr`) — it was raw only here. For fuzz/mine/sequence the
            # target is `"#{scheme}://#{host}:#{port}"` built from the plan's origin, and a
            # flow-seeded job takes that host off a capture: `flows.host` round-trips a byte
            # above 0x7F (nothing rejects it — `Import::Builder::HOST_INVALID` covers only
            # `[\x00-\x20\x7f]`) and `FlowRequest.parse_target` passes it through, so
            # `fuzz_status` could put invalid UTF-8 on the wire while `list_jobs` for the same
            # job stayed clean. This surface is stdio JSON-RPC, where that is a transport-level
            # protocol violation rather than a display glitch (see `Serialize.issue`).
            j.field "target", Serialize.text(a.target)
            j.field "rate", a.rate
            j.field "concurrency", a.concurrency
            j.field "max_requests", a.max_requests
            j.field "started_at", a.started_at_ms
            j.field "started_at_iso", Gori.iso_micros(a.started_at_ms * 1000)
            j.field "ended_at", ended_at_ms
            if e = ended_at_ms
              j.field "ended_at_iso", Gori.iso_micros(e * 1000)
              j.field "elapsed_ms", e - a.started_at_ms
            end
          end
        end
      end

      # `0` (and below) is "no override" — the engine default — as `rate: 0` is "unlimited" on
      # this same tool and `--timeout 0` is refused on the CLI. It used to clamp UP to 1 ms, so
      # a caller writing the conventional zero got every send timed out and a `done` verdict
      # about a test they never asked for. Every MCP `timeout_ms` reads through this one rule
      # (send_request, grpc_reflect and cache_deception_check each once clamped 0 to 1 ms;
      # discover_start once read it with no ceiling, so a stop waited on a stalled origin for good).
      private def fuzz_timeout(h) : Time::Span?
        optional_int_arg(h, "timeout_ms").try { |ms| ms <= 0 ? nil : ms.clamp(1_i64, 600_000_i64).milliseconds }
      end

      # `sse_max_events` / `sse_max_ms` over the tool's default (#1631): an absent argument takes
      # the default's axis and 0 switches it off — the CLI's `--sse-events` / `--sse-time`.
      private def sse_bound(h, default : Repeater::StreamBound) : Repeater::StreamBound?
        Repeater::StreamBound.resolve(sse_axis(h, "sse_max_events"),
          sse_axis(h, "sse_max_ms").try(&.clamp(0_i64, 3_600_000_i64).milliseconds), default)
      end

      # One axis of `sse_bound`. A negative one is refused, as the CLI's `--sse-events` is:
      # read as "no limit", it switched the bound off for a caller who meant to tighten it.
      private def sse_axis(h, key : String) : Int64?
        v = optional_int_arg(h, key)
        raise ArgError.new("invalid '#{key}' (must not be negative; 0 = no limit)", key) if v && v < 0
        v
      end

      # The two arguments' schema, worded with the tool's default.
      private def sse_props(s : SchemaBuilder, default : Repeater::StreamBound) : Nil
        s.field "sse_max_events", intprop("SSE only: stop after this many events (default #{default.max_events}; 0 = no limit); the events so far are the body, with `bounded`")
        s.field "sse_max_ms", intprop("SSE only: stop after this many ms of streaming (default #{default.max_time.try(&.total_milliseconds.to_i)}; 0 = no limit)")
      end

      private def clamp_nonneg(n : Int64?) : Int32
        return 0 unless n
        n.clamp(0_i64, Int32::MAX.to_i64).to_i
      end

      # An error Result when `s` is a present, non-blank, UNRECOGNISED severity;
      # nil when it's absent/blank (caller's default) or a valid label. Shared by
      # create + update so both reject the same typos.
      private def bad_severity(s : String?) : Result?
        return nil if s.nil? || s.strip.empty?
        return nil if severity_from(s)
        Result.new("invalid severity: #{s} (#{SEVERITIES.join("|")})", is_error: true)
      end

      # The optional `cvss` argument as {value, clear}. THREE readings, because an agent has
      # three things to say: absent means "leave it alone", JSON null or an empty string
      # means "clear it", and anything else is the value. Read in one place because the two
      # call sites had each spelled it out and only one of them treated null as a clear.
      # A JSON number rides through `to_s`, so `cvss: 9.8` works as well as `"9.8"`.
      # update_issue reads its `host` the same way (#1686).
      private def cvss_arg(h, key : String = "cvss") : {String?, Bool}
        node = h[key]?
        return {nil, false} unless node
        return {nil, true} if node.raw.nil?
        s = (node.as_s? || node.to_s).strip
        s.empty? ? {nil, true} : {s, false}
      end

      # Refuse a cvss nothing can score rather than storing it. An agent typo would otherwise
      # land in a column the Issues list, `cvss:` queries and every export read through a
      # parser that answers nil for it — a written field the tool reported success on. Same
      # shape as bad_severity/bad_status.
      private def bad_cvss(s : String?) : Result?
        return nil if s.nil?
        return nil if Gori::Cvss.valid?(s)
        Result.new("invalid cvss: #{s} (a vector like CVSS:3.1/AV:N/... or a score 0.0-10.0)", is_error: true)
      end

      private def bad_status(s : String?) : Result?
        return nil if s.nil? || s.strip.empty?
        return nil if status_from(s)
        Result.new("invalid status: #{s} (#{ISSUE_STATUSES.join("|")})", is_error: true)
      end

      # --- helpers ------------------------------------------------------------

      # TOOL_DISABLED, not UNKNOWN_TOOL: the tool exists and the operator can turn it back on,
      # which is the one thing the agent can usefully tell them. The attempted call is recorded
      # separately from executed agent actions, with no argument values, and repeated attempts
      # for the same tool/group are coalesced for this project's current server binding.
      private def permission_denied(name : String, key : String, exec_why : String = "it runs a local command") : Result
        log_permission_denial(name, key)
        title = Settings.mcp_permission(key).try(&.title) || key
        what = if TOOL_PERMISSIONS[name]? == key || FENCE_TOOLS.includes?(name)
                 "tool '#{name}'"
               else
                 why = case key
                       when "exec"  then exec_why
                       when "write" then name == "export_openapi" ? "it writes a file" : "it writes project data"
                       else              "it sends traffic"
                       end
                 "this '#{name}' call (#{why})"
               end
        err("#{what} is disabled by the operator: \"#{title}\" is switched off in gori " \
            "Settings › AI › MCP permissions. Ask the operator to allow it; the change applies " \
            "when this MCP server is started again.", "TOOL_DISABLED")
      end

      private def feature_disabled(name : String, key : String) : Result
        title = Settings.mcp_feature(key).try(&.title) || key
        err("tool '#{name}' is disabled by the operator: \"#{title}\" is turned off in gori " \
            "Settings › AI › MCP features. Ask the operator to enable it; the change applies " \
            "when this MCP server is started again.", "TOOL_DISABLED")
      end

      # The `exec` group's refusal, for a handler about to accept an argument that makes gori
      # run a program on this machine — a pipe rule, an exec probe rule, a mine hook, a fuzz
      # `¦chain` with an `exec:` step — or serve its files (`file_stub_refusal`). Asked INSIDE the tool rather than in
      # `call_denied_permission`, because most of these answers need state the call does not
      # carry (is the rule being enabled a pipe rule? does the saved chain a marker names run a
      # command?). The same TOOL_DISABLED answer and the same Activity event as a switched-off
      # tool, so an agent and an operator read both refusals one way.
      #
      # It gates what an agent AUTHORS or ARMS, not what the operator armed: a probe_scan still
      # runs the operator's enabled exec rules, as the capture pipeline already does over every
      # flow the agent sends.
      #
      # *what* is the command (or the text that carries it), for the card: "Allow create_rule?"
      # without it asks the operator to approve a program they cannot see.
      private def exec_refusal(what : String?, why : String = "it runs a local command") : Result?
        return permission_denied(@calling || "", "exec", why) if @denied_permissions.includes?("exec")
        exec_approval(what)
      end

      # A distinct event kind keeps a refused call out of `recent_agent_actions`, which credits
      # executed actions only. One event per (tool, permission group) and project per Tools
      # lifetime bounds retry loops without adding a time-based query or a schema/index. The
      # project event retention is the outer storage cap; raw arguments are deliberately absent.
      private def log_permission_denial(name : String, key : String) : Nil
        return unless @allow_actions
        return unless s = @store

        if @permission_denial_log_db_path != @db_path
          @permission_denial_log_db_path = @db_path
          @permission_denials_logged.clear
        end

        logged = {name, key}
        return if @permission_denials_logged.includes?(logged)

        event_id = s.insert_event("agent", PERMISSION_DENIAL_EVENT_KIND, "warn",
          "#{name} denied (TOOL_DISABLED; permission=#{key})",
          payload: name, actor: Gori::FlowSource.surface.try(&.token), actor_label: session_label)
        # `insert_event` returns 0 when its write is dropped; leave the pair retryable then.
        @permission_denials_logged << logged if event_id > 0
      rescue ex
        Log.warn(exception: ex) { "event feed: failed to log denied MCP permission for #{name}" }
      end

      private def gated(& : -> Result) : Result
        return err("tool disabled (gori mcp --read-only)", "TOOL_DISABLED") unless @allow_actions
        yield
      end

      # Build a coded error Result (the structured-error contract). `code` is a
      # stable machine token (NOT_FOUND, INVALID_ARGUMENT, QUERY_SYNTAX,
      # NETWORK_ERROR, BUDGET_EXHAUSTED, PROJECT_BUSY, …); `retryable` tells a
      # caller whether the same call may succeed later; `field` names the offending
      # argument; `details` carries extra machine data. Human text stays in `text`.
      private def err(message : String, code : String, *, field : String? = nil,
                      retryable : Bool = false, details : JSON::Any? = nil) : Result
        Result.new(message, is_error: true, error_code: code, field: field,
          retryable: retryable, details: details)
      end

      # A listing as `{items: […]}`, for the tools whose natural answer is a bare array. Every
      # other tool answers an object, and a caller handling results generically should not
      # have to special-case four of them. Keyed `items` because that is exactly how
      # `Server#emit_structured` already wrapped their bare array for `structuredContent`, so
      # a client reading the structured half sees the same object it always did.
      private def items_result(array_json : String) : Result
        Result.new(JSON.build { |j| j.object { j.field("items") { j.raw(array_json) } } })
      end

      # A resource-not-found error (bad flow/repeater/issue/note/rule/job id).
      private def not_found(message : String) : Result
        err(message, "NOT_FOUND")
      end

      # A store write that couldn't be persisted (cross-process SQLite lock held by
      # a capturing TUI, or an unwritable disk) — transient, so retryable.
      private def busy(message : String) : Result
        err(message, "PROJECT_BUSY", retryable: true)
      end

      # Emits scope_decision / matched scope_rule_id / effective_host onto an
      # active tool's result object so the send's scope evidence is self-contained — and the
      # active `session_slot` it went out as, the line `gori run` prints as `slot: sending as NAME`.
      # (authorize_start does not call this: an Authorize run wears no active slot.)
      # `slot: false` for a send that never takes the active slot's overlay (`grpc_reflect`'s
      # client, a field-native `h2_fields` send): naming an identity the request did not carry is
      # the wrong way for this to be wrong.
      private def emit_scope(j : JSON::Builder, sc : ScopeCheck, slot : Bool = true) : Nil
        j.field "scope_decision", sc.decision
        j.field "scope_rule_id", sc.rule_id if sc.rule_id
        j.field "effective_host", Serialize.text(sc.host)
        Env.active_slot_name.try { |name| j.field "session_slot", Serialize.text(name) } if slot
      end

      # A string-shaped argument, held to the same "lenient, but never SILENT" contract every
      # other primitive on this surface already has.
      #
      # `h[key]?.try(&.as_s?)` alone answered nil for EVERY non-string shape, and each of the
      # ~180 callers reads a nil as "the caller did not pass it". So a mistyped argument was
      # accepted, checked against nothing, and discarded: `add_scope_rule{pattern: 8080}` came
      # back "missing required 'pattern'" for a value it had just been handed, and
      # `create_note{text: [1,2]}` stored an EMPTY note and reported success. The same nil
      # reaching a tool with a documented default silently ran the default instead — the
      # failure `bool_value` describes for `probe_scan{active: 1}`, spent on a string.
      #
      # A JSON scalar is COERCED, matching `header_pairs`' `v.as_s? || v.to_s` for header
      # values and `int`'s acceptance of a numeric string: an unquoted `8080` in a string slot
      # says one thing only. An array/object is REFUSED BY NAME — `JSON::Any#to_s` renders a
      # Hash in CRYSTAL syntax (`{"a" => 1}`, not JSON), so coercing one would put text the
      # caller never wrote into the store or onto the wire, which is worse than the drop. A
      # JSON null stays ABSENT, which is what `present?` already means everywhere else.
      #
      # Raising is safe at every call site: `call` rescues `Gori::Error` into a clean
      # INVALID_ARGUMENT. The one argument read BOTH ways — `ws_out_messages`, string or
      # array — tries its array branch first, so only the object shape reaches here, and
      # refusing that is the point (it used to store zero frames).
      private def str(h, key : String) : String?
        v = h[key]?
        return nil if v.nil? || v.raw.nil?
        if s = v.as_s?
          return s
        end
        if shape = container_shape(v)
          raise Gori::Error.new("invalid '#{key}' (expected a string, got #{shape})")
        end
        v.to_s
      end

      # A string argument that is NOT coerced: only a genuine JSON string will do. For the
      # `*_base64` arguments, whose whole contract is "these exact octets" — `base64_str`
      # answered nil for a non-string, so `base64_str(h, "request_base64") || str(h, "request")`
      # silently stored the NON-byte-exact request and reported success. Coercing would be
      # worse than the drop here: `1234` would `to_s` into a string that DECODES (3 octets),
      # so gori would send bytes the caller never named at all.
      #
      # `expected` words the refusal, because this reader also guards the arguments that ARE
      # the wire message (`body`, `raw`) rather than a base64 envelope for one — the same split
      # `RequestBuilder.wire_str` makes, and the reason it exists: a body handed over as an
      # object has no defensible serialization, so guessing at one invents a Content-Length
      # the caller never stated.
      private def strict_str(h, key : String, expected : String = "a base64 string") : String?
        v = h[key]?
        return nil if v.nil? || v.raw.nil?
        v.as_s? || raise Gori::Error.new("invalid '#{key}' (expected #{expected})")
      end

      # "an array" / "an object", or nil for a scalar — the shapes `str` must refuse.
      private def container_shape(v : JSON::Any) : String?
        return "an array" if v.as_a?
        return "an object" if v.as_h?
        nil
      end

      # One entry of a string LIST, under `str`'s rule: a scalar is coerced, a container is
      # refused by name. `arr.compact_map(&.as_s?)` silently DROPPED the entry instead, so
      # `cookie_crack{secrets:["nope",12345]}` tried 1 of the 2 candidates and answered
      # `found:false` — a false negative with `isError:false` — and `sequence_analyze` rated
      # the randomness of a sample two thirds the size of the one submitted. Same fix, same
      # reason as `ws_out_messages_arg`'s (its `compact_map` stored 2 of 4 frames and called
      # it a clean send).
      private def str_entry(v : JSON::Any, key : String) : String
        if s = v.as_s?
          return s
        end
        if (shape = container_shape(v)) || v.raw.nil?
          raise Gori::Error.new("invalid '#{key}' entry #{v.to_json} (expected a string, got #{shape || "null"})")
        end
        v.to_s
      end

      # A list-of-strings argument in any shape a client sends: a real array, a JSON-ENCODED
      # array (LLM clients stringify — `string_array_arg` accepts the same two), or a BARE string as
      # a one-element list, which is what a caller with a single secret reaches for and which
      # used to become an empty list and an error naming the argument it had just supplied.
      # Anything else is refused rather than silently emptied.
      private def str_list(h, key : String) : Array(String)
        raw = h[key]?
        return [] of String if raw.nil? || raw.raw.nil?
        if s = raw.as_s?
          return [] of String if s.strip.empty?
          if s.lstrip.starts_with?('[') && (parsed = (JSON.parse(s) rescue nil)) && (arr = parsed.as_a?)
            return arr.map { |v| str_entry(v, key) }
          end
          return [s]
        end
        # A bare SCALAR is one candidate, exactly as a bare string is: `secrets: 12345` is a
        # single numeric secret, which is the same shape as the numeric ENTRY this reader was
        # fixed to stop dropping. Only a container in a list slot has no reading, and
        # `str_entry` is what says so — naming the shape actually sent, rather than telling a
        # caller who wrote a number that it passed an object.
        arr = raw.as_a? || return [str_entry(raw, key)]
        arr.map { |v| str_entry(v, key) }
      end

      # A list-of-IDS argument, in the shapes a caller reaches for: a real array of integers,
      # a JSON-encoded array, a bare id, or a comma list. Built on `str_list`, so the leniency
      # about the CONTAINER is the same one every other list argument here gives.
      #
      # Strict about the ENTRIES, though: a non-integer is NAMED and raises rather than being
      # dropped. Silently skipping one would act on a smaller selection than the caller asked
      # for and report it as complete — which, on the tools that take this, is a delete.
      # Callers rescue `Gori::Error` and return the message as INVALID_ARGUMENT.
      #
      # Duplicates are collapsed, order preserved: a caller that names one id twice means one
      # object, and leaving the repeat in would double every per-id line of the report.
      #
      # `unique: false` keeps the repeats, for the one list where they mean something: a flow
      # that sends the same request twice.
      private def id_list_arg(h, key : String, *, unique : Bool = true) : Array(Int64)
        ids = [] of Int64
        seen = Set(Int64).new
        str_list(h, key).each do |entry|
          entry.split(',').each do |tok|
            t = tok.strip
            next if t.empty?
            id = t.to_i64? || integral_id(t) || raise Gori::Error.new(
              "invalid #{key.inspect} entry #{t.inspect} (expected an integer id)")
            next if unique && seen.includes?(id)
            seen << id
            ids << id
          end
        end
        ids
      end

      # `3.0`, the shape `int` already accepts for a single id because many encoders emit every
      # number as a float — a list entry arrives through `str_entry` as that text, and refusing
      # it made `ids: [3.0]` fail where `id: 3.0` worked. `3.5` is still no id.
      private def integral_id(t : String) : Int64?
        f = t.to_f? || return nil
        return nil unless f.finite? && f == f.trunc && f.abs <= 9_007_199_254_740_992.0
        f.to_i64
      end

      # The schema for an `id_list_arg` property: the `oneOf` that advertises all three
      # accepted shapes. One builder, so a second list-of-ids argument cannot advertise a
      # different grammar from the one `id_list_arg` actually reads.
      private def id_list_prop(description : String) : JSON::Any
        JSON.parse(%({"description":#{description.to_json},"oneOf":) +
                   %([{"type":"array","items":{"type":"integer"}},{"type":"integer"},{"type":"string"}]}))
      end

      # A `*_base64` argument decoded into the exact bytes it names, as a String (Crystal
      # Strings are byte buffers, so an invalid-UTF-8 payload survives to the store and the
      # wire — every path that has to RENDER it scrubs at the projection instead).
      #
      # JSON-RPC arguments are UTF-8 text, so a `request`/`body` string is put on the wire as
      # its UTF-8 ENCODING: `é` leaves as `\xc3\xa9`. That made latin-1 payloads, invalid-UTF-8
      # traversal bypasses and binary bodies inexpressible from MCP. Invalid base64 raises
      # rather than falling back: a caller reaching for this argument wants exact bytes, and
      # silently sending different ones is the failure it came here to avoid.
      private def base64_str(h, key : String) : String?
        s = strict_str(h, key)
        return nil if s.nil? || s.empty?
        begin
          String.new(Base64.decode(s))
        rescue
          raise Gori::Error.new("'#{key}' is not valid base64")
        end
      end

      # Whether `key` is present with a non-null value (a JSON null reads as
      # "absent" for our purposes). Lets a caller tell a missing arg from one that
      # was supplied but couldn't be coerced.
      private def present?(h, key : String) : Bool
        v = h[key]?
        return false unless v
        !v.raw.nil?
      end

      # `present?`, minus the values that name nothing: an empty string, an empty object, an
      # empty array. A client that fills every declared property of a schema sends `url: ""`
      # and `headers: {}` beside the two arguments it actually means, and a gate reading those
      # as "the caller passed url" refuses a call that says exactly one thing. It is also the
      # reading two neighbours already give the same shape — `RequestBuilder.verbatim?` treats
      # `raw_base64: ""` as absent, `fuzz_template_source` a blank `template` — so a gate on
      # `present?` and a builder on `.presence` would disagree about one call.
      private def describes?(h, key : String) : Bool
        return false unless v = h[key]?
        describes_value?(v)
      end

      private def describes_value?(v : JSON::Any) : Bool
        case raw = v.raw
        when Nil                 then false
        when String, Array, Hash then !raw.empty?
        else                          true
        end
      end

      # Error text for a REQUIRED integer id that didn't coerce: distinguishes a
      # genuinely absent arg from one that was supplied but isn't an integer (e.g.
      # 1.9 or "oops"), so the caller isn't told "missing" for a value it did send.
      private def id_error(h, key : String) : String
        present?(h, key) ? "invalid '#{key}' (expected an integer)" : "missing required '#{key}'"
      end

      # A required argument absent or unreadable, raised by `required_id` / `required_str` and
      # answered by `call` as INVALID_ARGUMENT naming `field`.
      class ArgError < Gori::Error
        getter field : String

        def initialize(message : String, @field : String)
          super(message)
        end
      end

      # The required integer argument `key`, or an `ArgError` worded by `id_error`.
      private def required_id(h, key : String) : Int64
        int(h, key) || raise ArgError.new(id_error(h, key), key)
      end

      # A file path argument. No path can hold a NUL, and every `File` call raises
      # `ArgumentError` on one, which `call`'s blanket rescue coded INTERNAL — "the server is
      # broken" for a mistake in the caller's own argument. Refused by name instead. Not
      # coerced either, `strict_str`'s rule with the field named: `str` turned
      # `{"output_path": true}` into a file named `true` in the server's cwd, and
      # export_openapi wrote there and reported success.
      private def path_str(h, key : String) : String?
        a = h[key]?
        return nil if a.nil? || a.raw.nil?
        v = a.as_s? || raise ArgError.new("invalid '#{key}' (expected a string path)", key)
        raise ArgError.new("'#{key}' contains a NUL byte, which no file path can hold", key) if v.includes?('\0')
        v
      end

      # The required string argument `key`, stripped, or an `ArgError` ("missing required 'key'",
      # then `hint`) when it is absent or blank. `blank: true` returns the value as sent and
      # refuses only its absence — for an argument where "" means something (clear, match all).
      private def required_str(h, key : String, hint : String? = nil, *, blank : Bool = false) : String
        v = str(h, key)
        v = v.try(&.strip).presence unless blank
        v || raise ArgError.new(hint ? "missing required '#{key}' #{hint}" : "missing required '#{key}'", key)
      end

      # One sentence for every MCP tool whose builder refused an env token that resolves to
      # nothing (#519). Shared rather than written per tool because, unlike the other plan
      # reasons, this one names no argument of the tool's own — the token is the whole fact
      # and the remedy is the same everywhere. Naming `set_env_var` matters more here than
      # on the other surfaces: an agent cannot see the token highlighted the way the TUI
      # operator can, so the message has to carry both the name and the way to fix it.
      # `detail` is the builder's spelled, comma-joined token list — `$ENV.TOKEN, $BIND.SESSION`
      # on a namespaced install, `$SESSION, $TOKEN` on a bare one (`Env.token_list` decides), so
      # the names an agent reads here are already in the spelling it has to write back.
      private def env_unresolved_error(detail : String?) : String
        if note = Gori::Env.totp_secret_refusal(detail) { |rest| env_unresolved_error(rest) }
          return note
        end
        refs = (detail || "").split(',').compact_map { |t| Gori::Env.parse_ref?(t) }
        if !refs.empty? && refs.all?(&.ns.gen?)
          # See the CLI's copy: a REGISTERED generator here is refused by POSITION, so pointing
          # an agent back at the catalog it already spelled correctly would loop it.
          if refs.all? { |r| Gori::Env.generator_hint?(r.name) }
            return "#{detail} #{refs.size == 1 ? "is a generator" : "are generators"} — generators " \
                   "mint at the send seam, in REQUEST text, and this value is resolved before the " \
                   "request is framed, so the token would go out literally. Write the value here, " \
                   "or remove the token"
          end
          return "unresolved generator #{detail} — choose a registered token from " \
                 "list_env.generators, or remove the token"
        end
        "unresolved env #{detail} — #{env_unresolved_remedy(detail)}, or remove the token"
      end

      # WHAT gives the named token a value, which is not one tool: `set_env_var` writes an env var,
      # and a BIND name has no setter at all — it is bound at SEND time by an extract rule that
      # captures it out of a response (or by a session slot that claims it), which is the whole
      # point of a binding and the reason `set_env_var` is the wrong advice for one. Naming it
      # anyway told an agent to persist a live session credential into the project as a static var:
      # stale by the next run, and precisely what `bindings.cr` documents itself as preventing.
      #
      # Read off the SPELLING, because that is all this shared sentence has. Under the namespaced
      # grammar the detail carries the namespace in the bytes (`$ENV.X` / `$BIND.X`), so each half
      # is named only when it is there; under the bare grammar a name carries no namespace and both
      # halves apply. Parsed through `Env.parse_ref?` — the inverse of the `Env.token_list` that
      # produced the detail — rather than by matching `"$BIND."` as text, so a non-default prefix
      # reads the same way.
      private def env_unresolved_remedy(detail : String?) : String
        refs = (detail || "").split(',').compact_map { |t| Gori::Env.parse_ref?(t) }
        bare = Settings.env_syntax.bare?
        env = bare || refs.empty? || refs.any?(&.ns.env?)
        bind = bare || refs.any?(&.ns.bind?)
        gen = refs.any?(&.ns.gen?)
        parts = [] of String
        parts << "set it with the set_env_var tool" if env
        parts << "bind it by capturing it with the create_extract_rule tool (a binding has no " \
                 "setter — it is bound at send time from a response)" if bind
        parts << "choose a registered token from list_env.generators" if gen
        parts.join(", or ")
      end

      # Coerce a JSON arg to Int64. Accepts a JSON integer, an INTEGRAL float
      # (100.0 → 100; many encoders emit ints as floats), and a numeric STRING
      # ("5" → 5) — clients/LLMs often serialize tool args as strings and the
      # schema's "integer" type is advisory, not enforced. A fractional float
      # (5.9) is rejected rather than silently truncated, so the number and
      # string encodings of the same value agree.
      #
      # A number OUTSIDE Int64 SATURATES to the nearest bound rather than answering nil.
      # `1e19` is the "no limit" value an LLM reaches for and its intent is unambiguous, so it
      # has to reach the caller's own `clamp` — answering nil fell back to a DEFAULT smaller
      # than any value the caller could have meant, and it made this reader's two halves
      # disagree, because `optional_int_arg` refuses a nil-while-present BY NAME and would
      # have turned a legal-but-huge number into an argument error. Saturating leaves nil
      # meaning exactly one thing: the value has no numeric reading at all.
      private def int(h, key : String) : Int64?
        v = h[key]?
        return nil unless v
        if i = v.as_i64?
          return i
        end
        if f = v.as_f?
          return nil unless f.finite? && f == f.trunc
          return Int64::MAX if f >= Int64::MAX.to_f64
          return Int64::MIN if f < Int64::MIN.to_f64
          return f.to_i64
        end
        s = v.as_s?
        return nil unless s
        s.to_i64? || saturated_digits(s)
      rescue OverflowError
        nil
      end

      # A digit run too large for Int64, saturated — the string encoding of the same
      # "as large as possible" the float branch above accepts. nil for anything that is not
      # a bare signed digit run, so `"fast"` / `"30s"` stay unreadable.
      private def saturated_digits(s : String) : Int64?
        t = s.strip
        negative = t.starts_with?('-')
        digits = t.lchop('-').lchop('+')
        return nil if digits.empty? || !digits.each_char.all?(&.ascii_number?)
        negative ? Int64::MIN : Int64::MAX
      end

      # The integer argument, or nil when absent — but a value that was SUPPLIED and has no
      # numeric reading (a container, `"fast"`, a fractional float) is refused BY NAME. Every
      # non-id integer argument on this surface used to read `int`'s nil as "not passed", so
      # `fuzz_start{rate:"fast", max_requests:{"n":1}}` answered `isError:false` and swept
      # with no rate limit and no request budget. Same contract `bool_arg` states for booleans
      # and `str` for strings: a lenient coercion is fine, a SILENT one is not.
      private def optional_int_arg(h, key : String) : Int64?
        value = int(h, key)
        if present?(h, key) && value.nil?
          raise ArgError.new("invalid '#{key}' (expected an integer)", key)
        end
        value
      end

      # A NUMBER-shaped argument: `rate` is the only one, and it is genuinely fractional.
      # `Config#rps` is a `Float64?` and `gori run fuzz --rate` parses it with `to_f?`, so half
      # a request per second — the pacing a fragile target needs — is expressible on the CLI and
      # in the engine. MCP read it through the integer reader, which first swallowed `0.5`
      # silently (rate unset ⇒ UNLIMITED, the opposite of what was asked) and then, once that
      # became a refusal, made it inexpressible from this surface at all.
      #
      # Same "supplied but unreadable is refused BY NAME" contract as `optional_int_arg`;
      # non-finite is refused too, since `Infinity` is not a rate.
      private def optional_float_arg(h, key : String) : Float64?
        v = h[key]?
        return nil if v.nil? || v.raw.nil?
        f = v.as_f? || v.as_s?.try(&.to_f?)
        raise Gori::Error.new("invalid '#{key}' (expected a number)") if f.nil? || !f.finite?
        f
      end

      private def bounded_int_arg(h, key : String, default : Int64, *, min : Int64,
                                  max : Int64 = Int64::MAX) : Int64
        value = optional_int_arg(h, key) || default
        if value < min
          raise Gori::Error.new("invalid '#{key}' (expected an integer >= #{min})")
        end
        value.clamp(min, max)
      end

      # Coerce ONE already-looked-up JSON value to a boolean, or nil when it is neither.
      #
      # This deliberately takes the VALUE and not `(h, key)`. The old `(h, key)` form invited
      # `bool(h, "x") || false`, which collapses "absent" and "unintelligible" into the same
      # answer — so `probe_scan{active: 1}` ran a PASSIVE scan and reported it as a clean
      # active one, `create_repeater{auto_content_length: 1}` stored the OPPOSITE of the
      # absent-default, and `discover_start{spider: 0}` crawled anyway while slipping past the
      # "at least one technique" guard `spider: false` correctly trips. That shape was fixed
      # twice on three flags and survived on fifteen others, so the shape itself is gone:
      # there is no longer any `(h, key)` boolean reader that can silently fall back.
      # `bool_arg` (absent → a stated default) and `optional_bool_arg` (absent → nil) are the
      # only two, and both NAME the argument when the value is unintelligible.
      private def bool_value(v : JSON::Any?) : Bool?
        return nil unless v
        return v.as_bool? unless v.as_bool?.nil?
        # Clients/LLMs often serialize tool args as strings (the schema's "boolean" is
        # advisory, not enforced) — accept "true"/"false" so a stringified flag isn't
        # silently coerced to false, mirroring int()'s leniency.
        case v.as_s?.try(&.downcase)
        when "true"  then true
        when "false" then false
        else              nil
        end
      end

      # The boolean argument, or `default` when the caller did not pass it. Raises on a value
      # that is neither a JSON boolean nor "true"/"false" — a lenient coercion is fine, a
      # SILENT one is not, and the alternative is running a different test than the one asked
      # for. Mirrors `bounded_int_arg`'s contract for integers.
      private def bool_arg(h, key : String, default : Bool) : Bool
        value = optional_bool_arg(h, key)
        value.nil? ? default : value
      end

      # The boolean argument as a THREE-state answer: true / false / nil for absent, for the
      # tools where "not passed" is a distinct outcome (keep the stored value, refuse as a
      # missing required arg, inherit from the seed flow). Unintelligible still raises.
      private def optional_bool_arg(h, key : String) : Bool?
        value = bool_value(h[key]?)
        if present?(h, key) && value.nil?
          raise Gori::Error.new("invalid '#{key}' (expected true or false)")
        end
        value
      end

      # The transport a call asks for, as `{http2, http3}` — never both true (#825). `http2` and
      # `http3` are one protocol choice spelled as two flags: an absent flag follows the seed
      # (`seed_h2` / `seed_h3`: a saved session's columns, a captured flow's version), and an
      # explicit one overrides it in every direction. `http3:false` on an HTTP/3 seed therefore
      # falls back to `http2` (the argument, else the seed's), never to HTTP/3; `http2:false`
      # alone says nothing about HTTP/3. Asking for both is refused up front in `call`
      # (`protocol_conflict`), before any tool reads either.
      private def transport_arg(h, seed_h2 : Bool = false, seed_h3 : Bool = false) : {Bool, Bool}
        h2 = optional_bool_arg(h, "http2")
        h3 = optional_bool_arg(h, "http3")
        h3 = seed_h3 && h2 != true if h3.nil?
        return {false, true} if h3
        {h2.nil? ? seed_h2 : h2, false}
      end

      # `http2:true` beside `http3:true` names two protocols for one send. Refused before
      # dispatch, as every other contradictory pair is, so no tool has to re-derive it.
      private def protocol_conflict(h) : Result?
        return nil unless bool_value(h["http2"]?) == true && bool_value(h["http3"]?) == true
        err("'http2' and 'http3' are one protocol choice — pass at most one of them as true",
          "INVALID_ARGUMENT", field: "http3")
      end

      # An enum argument named by its `label`: `dft` when absent or blank, else the member, else
      # the INVALID_ARGUMENT refusal — never a clamp, since clamping "globl" to project would
      # report success for an edit the caller meant to make everywhere. Matched on `label`
      # rather than through `parse?`, which folds separators and so accepts spellings the enum
      # never advertises (`shortcircuit` for `short_circuit`); one list — `values` — backs the
      # match, the refusal sentence and the schema's `enum` alike. Case is folded.
      private def label_arg(h, key : String, enum_type : E.class, dft : E, *, strip : Bool = true) : E | Result forall E
        raw = str(h, key)
        raw = raw.strip if raw && strip
        return dft if raw.nil? || raw.empty?
        enum_type.values.find { |v| v.label == raw.downcase } ||
          err("invalid '#{key}' (expected #{enum_type.values.join("|", &.label)})", "INVALID_ARGUMENT", field: key)
      end

      # A filter argument whose column holds a CLOSED set of strings: the value, nil when the
      # caller did not narrow, or the refusal. Blank reads as absent, and the match is on the
      # normalised form — every sibling reader on this surface strips and downcases, and a
      # filter that refuses `"Agent"` while accepting `"agent"` would be the strictest reader
      # in the file for no reason anyone could infer from the schema.
      private def closed_filter(h, key : String, values : Array(String)) : (String | Result)?
        raw = str(h, key).try(&.strip.downcase).presence
        return nil unless raw
        return raw if values.includes?(raw)
        err("invalid #{key.inspect} #{raw.inspect} (expected #{values.join(" | ")})",
          "INVALID_ARGUMENT", field: key)
      end

      private def clamp(n : Int64?, default : Int32, max : Int32) : Int32
        return default unless n
        n.clamp(1_i64, max.to_i64).to_i
      end

      # One tool's `limit`: its default and ceiling, read by BOTH the handler's clamp and the
      # schema (`limitprop`) so the two cannot drift (#1394). Before, the numbers lived only in
      # description prose beside a clamp spelling them again, on 23 tools.
      record PageLimit, default : Int32, max : Int32

      private def clamp(n : Int64?, limit : PageLimit) : Int32
        clamp(n, limit.default, limit.max)
      end

      # One call's page: what the caller asked for (nil when absent) beside the clamped values
      # served, so `emit_page` can echo a request that was coerced rather than honoured.
      record Page, req_off : Int64?, req_lim : Int64?, offset : Int32, limit : Int32

      # The most serialized row bytes one list reply carries (#1649). A row COUNT does not bound
      # a reply: a list_history row is ~450 bytes and a sitemap entry more, so the advertised
      # `limit` maximums produced 190–230 KB replies that Claude Code turned into a "result
      # exceeds maximum allowed tokens" error. Kept well under that client's cap (25k tokens),
      # the tightest one known. Sized by MEASURED tokens, not bytes÷4: dense list JSON runs
      # ~2.6 bytes a token, so the 64 KB this once was sat on the cap itself, and 6 of 64 eval
      # runs had a 65,364-character list_history reply refused on their first call. 40 KB is
      # 20k tokens even at 2 bytes a token.
      REPLY_ROWS_BUDGET = 40 * 1024

      # Each of `rows` serialized on its own, as many as fit REPLY_ROWS_BUDGET, in order. Always
      # at least one, so a page whose first row alone is larger still moves the cursor. The
      # caller emits the parts with `raw_rows` and treats `parts.size < rows.size` as a cut:
      # `has_more` stays true and the reply says `cut_by: "bytes"`, so a short page is never
      # read as the end of the data. `used` is what earlier lists of the same reply already
      # spent, so two lists share one budget; the first row of each still always fits.
      private def fit_rows(rows : Array(T), used : Int32 = 0, & : JSON::Builder, T, Int32 ->) : Array(String) forall T
        budget = RowBudget.new(used)
        rows.each_with_index do |r, i|
          break unless budget.add(JSON.build { |rj| yield rj, r, i })
        end
        budget.parts
      end

      # A page can contain hundreds of short rows. Reuse a JSON builder
      # only within the page, copying each finished row before rewinding.
      # The last row can own the buffer, including an oversized first row.
      private def buffered_rows(rows : Array(T), capacity : Int32,
                                & : JSON::Builder, T, Int32 ->) : Array(String) forall T
        return [] of String if rows.empty?
        budget = RowBudget.new
        io = String::Builder.new(capacity)
        json = JSON::Builder.new(io)
        rows.each_with_index do |row, i|
          json.document do
            yield json, row, i
          end
          if i == rows.size - 1 || io.bytesize >= REPLY_ROWS_BUDGET
            budget.add(io.to_s)
            break
          end
          break unless budget.add(String.new(io.buffer, io.bytesize))
          io.back(io.bytesize)
        end
        budget.parts
      end

      # The page envelope needs room even for zero or one result.
      # Keep the default for a single oversized first row.
      private def page_json(parts : Array(String), &) : String
        bytes = parts.sum(0_i64, &.bytesize.to_i64)
        capacity = bytes > REPLY_ROWS_BUDGET ? 64 : bytes.to_i + parts.size + 256
        String.build(capacity) do |io|
          JSON.build(io) { |j| yield j }
        end
      end

      # REPLY_ROWS_BUDGET for a page collected one serialized row at a time, for the callers
      # `fit_rows` cannot serve (a streamed store read, a serializer with side effects). `add`
      # keeps a row while it fits, the first one always, and refuses it and every row after.
      private class RowBudget
        getter parts = [] of String
        getter? cut = false

        def initialize(@used : Int32 = 0)
        end

        # `extra`: bytes the row brings outside itself (a probe row's first use of a `codes` entry).
        def add(part : String, extra : Int32 = 0) : Bool
          return false if @cut
          if !@parts.empty? && @used + part.bytesize + extra > REPLY_ROWS_BUDGET
            @cut = true
            return false
          end
          @parts << part
          @used += part.bytesize + extra
          true
        end
      end

      private def raw_rows(j : JSON::Builder, parts : Array(String)) : Nil
        j.array { parts.each { |p| j.raw(p) } }
      end

      private def emit_cut(j : JSON::Builder, cut : Bool) : Nil
        j.field "cut_by", "bytes" if cut
      end

      # `has_more`, and `next_offset`: the `offset` that continues an offset-paged list, so a
      # caller never derives it (one evaluator guessed `offset + limit` after a byte-cut page
      # and re-read rows). null when nothing follows, as `get_response_body_chunk` spells it.
      # `live`: a job still running, whose next poll continues from there even with no more now.
      private def emit_more(j : JSON::Builder, more : Bool, next_offset : Int, live : Bool = false) : Nil
        j.field "has_more", more
        j.field "next_offset", (more || live) ? next_offset : nil
      end

      # `rows` from `offset` on, for a list paged by `offset` alone (REPLY_ROWS_BUDGET ends the
      # page, not a `limit`); `emit_offset_page` writes its fields.
      private def offset_slice(rows : Array(T), offset : Int32) : Array(T) forall T
        rows[offset..]? || [] of T
      end

      # The `offset` of a list paged by it alone (`offset_slice`): a `Page` with no limit, so
      # `emit_offset_page` echoes a negative or oversized offset as clamped, as `emit_page` does.
      private def offset_args(h) : Page
        req_off = optional_int_arg(h, "offset")
        Page.new(req_off, nil, clamp_nonneg(req_off), 0)
      end

      # The pagination fields of an `offset_slice` page: returned/offset, the clamp echo,
      # `cut_by` when the budget kept fewer than `page_size` rows, and `has_more` against the
      # `total` rows the offset counts from. Each tool names its own total.
      private def emit_offset_page(j : JSON::Builder, pg : Page, returned : Int32,
                                   page_size : Int32, total : Int32) : Nil
        j.field "returned", returned
        j.field "offset", pg.offset
        emit_clamp(j, pg.req_off, pg.offset, pg.req_lim, pg.limit)
        emit_cut(j, returned < page_size)
        emit_more(j, pg.offset + returned < total, pg.offset + returned)
      end

      private def page_args(h, limit : PageLimit) : Page
        req_off = optional_int_arg(h, "offset")
        req_lim = optional_int_arg(h, "limit")
        Page.new(req_off, req_lim, clamp_nonneg(req_off), clamp(req_lim, limit))
      end

      # The pagination fields of an object-returning list tool, in the order they all use:
      # returned/offset/limit and the clamp echo, `cut_by` when REPLY_ROWS_BUDGET ended the page
      # before `limit` did (`fit_rows`), then — given a `total` — that total under `total_key`
      # and `has_more`/`next_offset` (`live` as `emit_more`). A caller with no `total` says them
      # itself (`emit_more`).
      private def emit_page(j : JSON::Builder, pg : Page, returned : Int32,
                            total : Int? = nil, total_key : String = "total", cut : Bool = false,
                            live : Bool = false) : Nil
        j.field "returned", returned
        j.field "offset", pg.offset
        j.field "limit", pg.limit
        emit_clamp(j, pg.req_off, pg.offset, pg.req_lim, pg.limit)
        emit_cut(j, cut)
        return unless total
        j.field total_key, total
        emit_more(j, pg.offset.to_i64 + returned < total, pg.offset.to_i64 + returned, live: live)
      end

      private def severity_from(s : String?) : Store::Severity?
        return nil unless s
        Store::Severity.parse?(s.strip)
      end

      private def status_from(s : String?) : Store::Status?
        return nil unless s
        # The schema's `enum` advertises the labels; the aliases (`fp`, `false_positive`, …)
        # are the filter bar's and the CLI's too, from the one table.
        Store::Status.from_name?(s)
      end

      # --- tools/list schema builders -----------------------------------------

      # The block declares inputs. An optional output schema describes successful structuredContent.
      private def tool(j : JSON::Builder, name : String, description : String, *, output_schema = nil, & : SchemaBuilder ->) : Nil
        # The ONE place every schema is emitted, which is why `--tools` filters here rather
        # than in the 30 `list_*_tools` methods: a tool added tomorrow is covered by
        # construction. `declared_args` is harvested from this same output, so a filtered-out
        # tool also leaves the argument validator — `call` refuses it by name before that
        # matters (see `filtered_out`).
        return if (f = @tool_filter) && !f.allows?(name)
        return if denied_permission(name)
        return if disabled_feature(name)
        sb = SchemaBuilder.new
        yield sb
        if withheld = @tool_filter.try(&.withheld_args(name))
          # A profile serving this tool in one mode (`ToolFilter::Profile#withheld`). Dropped
          # from the schema, so `declared_args` — harvested from this output — refuses them too.
          withheld.each do |arg|
            raise "internal: #{name}: withheld argument '#{arg}' is not in its schema" unless sb.properties.any? { |(pname, _)| pname == arg }
          end
          sb.properties.reject! { |(pname, _)| withheld.includes?(pname) }
          sb.required.reject! { |r| withheld.includes?(r) }
        end
        withhold_waiver(name, sb)
        required = sb.required
        # Taken before the aliases are added, and after `withheld`, so a hint never names an
        # argument this server does not take.
        groups = sb.one_of.map(&.select { |arg| sb.properties.any? { |(pname, _)| pname == arg } })
        if aliases = ARG_ALIASES[name]?
          # Each alias is advertised as its real argument's own schema under a one-line
          # description, and the real argument stops being `required` (see `ARG_ALIASES`).
          aliases.each do |alias_name, canonical|
            schema = sb.properties.find { |(pname, _)| pname == canonical }.try(&.[1])
            raise "internal: #{name}: alias '#{alias_name}' names no argument '#{canonical}'" unless schema
            aliased = schema.as_h.dup
            aliased["description"] = JSON::Any.new("alias of '#{canonical}'")
            sb.field alias_name, JSON::Any.new(aliased)
          end
          targets = aliases.values.to_set
          @aliased_required[name] = required.select { |r| targets.includes?(r) }
          required = required.reject { |r| targets.includes?(r) }
          @aliased_required[name].each { |canonical| groups << [canonical] + aliases.compact_map { |a, c| a if c == canonical } }
        end
        # An either-of requirement JSON Schema could only state with a top-level `anyOf`, which
        # several MCP clients refuse (see `ARG_ALIASES`). Left unstated, `required: []` reads as
        # "call me with {}" and a model spent a turn on the refusal (#1553, #1559), so it is
        # said in the description.
        hints = groups.select { |g| g.size > 1 }.map { |g| "Requires one of: #{g.join(", ")}." }
        description = "#{description} #{hints.join(" ")}" unless hints.empty?
        read_only = READ_ONLY_TOOLS.includes?(name)
        j.object do
          j.field "name", name
          j.field "description", description
          # The hints a client uses to decide what it may run unattended. `readOnlyHint` is
          # the one that matters here — a workbench whose action tools send attack traffic
          # has to be able to say which of its tools only read — and it is derived from the
          # same `@[Tool]` declaration `--read-only` enforces (`read_only` defaults to
          # `!gated`), so the two differ only on the short list of exceptions spelled there
          # (see the `read_only` note in tool.cr).
          #
          # The other three are stated only where gori can truthfully give the NON-default
          # answer, and left unstated everywhere else, where the spec's default (`true` for
          # open-world and destructive) is the conservative side. A read tool never dials, so
          # it is closed-world; a writer opts in on its own `@[Tool]` (`open_world:`,
          # `destructive:`, `idempotent:`, see tool.cr), so an unclassified tool errs safe.
          j.field("annotations") { emit_annotations(j, name, read_only) }
          j.field "inputSchema" do
            j.object do
              j.field "type", "object"
              j.field "properties" do
                # Record precisely the names sent to the client, after filtering
                # and alias expansion, without parsing the catalogue back.
                names = Set(String).new(sb.properties.size)
                j.object do
                  sb.properties.each do |pname, schema|
                    names << pname
                    j.field(pname) { schema.to_json(j) }
                  end
                end
                @declared_args[name] = names
              end
              # The advertised contract, spelled the way `unknown_args` enforces it (#1140).
              # Omitting `additionalProperties` means "extras are fine" in JSON Schema, and
              # `call` refuses them — so a validating client was handed one contract and the
              # model was scored against another: a typo it could have caught client-side
              # travelled to the server and came back INVALID_ARGUMENT instead.
              #
              # The `_`-prefixed exemption `unknown_args` keeps is deliberately NOT advertised
              # here. Spelling it needs `patternProperties`, which is outside the JSON Schema
              # subset several clients accept when they convert an MCP `inputSchema` into
              # their provider's tool schema — one unparseable keyword on all 179 tools costs
              # every such client the whole catalogue, to promise an extension MCP puts in
              # `params._meta` rather than in `params.arguments` anyway. So the validator
              # stays the more PERMISSIVE of the two, which is the safe direction: a caller
              # that followed the schema can never be surprised by it.
              j.field "additionalProperties", false
              j.field "required" do
                j.array { required.each { |r| j.string r } }
              end
            end
          end
          j.field "outputSchema", output_schema if output_schema
        end
      end

      private def emit_annotations(j : JSON::Builder, name : String, read_only : Bool) : Nil
        j.object do
          j.field "readOnlyHint", read_only
          j.field "destructiveHint", false if ADDITIVE_TOOLS.includes?(name)
          j.field "idempotentHint", true if IDEMPOTENT_TOOLS.includes?(name)
          j.field "openWorldHint", false if read_only || CLOSED_WORLD_WRITERS.includes?(name)
        end
      end

      private def strprop(desc : String) : JSON::Any
        prop("string", desc)
      end

      # A string argument with a CLOSED value set (see the value-set constants above).
      # Emits JSON Schema `enum` alongside the description, which is what lets an MCP client
      # both SHOW the model the legal values and reject an illegal one before the call is
      # made — the difference between one correct call and a guess-refuse-guess loop.
      #
      # `desc` should carry the MEANING and the default; it no longer has to repeat the list,
      # and repeating it is how the list came to drift in the first place.
      private def enumprop(desc : String, values : Enumerable(String)) : JSON::Any
        schema = prop("string", desc)
        schema.as_h["enum"] = JSON::Any.new(values.map { |value| JSON::Any.new(value) }.to_a)
        schema
      end

      # For an argument that is genuinely fractional (`rate` — see `optional_float_arg`).
      # Declaring it `integer` while the engine takes a Float64 is how a half-request-per-second
      # pacing came to be inexpressible from this surface.
      private def numprop(desc : String) : JSON::Any
        prop("number", desc)
      end

      private def intprop(desc : String) : JSON::Any
        prop("integer", desc)
      end

      # An integer argument whose default and range are machine-readable (`default`, `minimum`,
      # `maximum`) as well as prose. Every one of these keywords is in the JSON Schema subset
      # the MCP clients' provider conversions accept (unlike `patternProperties`, see `tool`).
      # `minimum: 1` is the documentation of what the clamp does to a 0 or a negative — and
      # the tools that echo a clamped value (`emit_clamp`) still say so per call.
      private def limitprop(desc : String, limit : PageLimit) : JSON::Any
        schema = intprop(desc)
        fields = schema.as_h
        fields["default"] = JSON::Any.new(limit.default)
        fields["minimum"] = JSON::Any.new(1)
        fields["maximum"] = JSON::Any.new(limit.max)
        schema
      end

      private def boolprop(desc : String) : JSON::Any
        prop("boolean", desc)
      end

      # A `headers` argument, declared in both shapes `RequestBuilder.header_pairs` reads: the
      # name->value map these tools have always taken, and the `[{name, value}]` list
      # `create_session_slot{set_headers}` and `authorize_start{identities}` take — which is
      # what an agent reaches for once it has read one of those schemas. Declaring only the
      # map left a validating client rejecting that call before gori ever saw it, and left the
      # model never told the shape was legal; same reasoning as `session_headers_prop`.
      private def header_map_prop(desc : String) : JSON::Any
        JSON.parse(%({"description":#{desc.to_json},"oneOf":[) +
                   %({"type":"object","additionalProperties":{"type":"string"}},) +
                   %({"type":"array","items":{"type":"object"}}]}))
      end

      private def arrprop(desc : String) : JSON::Any
        arrayprop(desc, "object")
      end

      private def strarrprop(desc : String) : JSON::Any
        arrayprop(desc, "string")
      end

      # Accepts a JSON array directly or a JSON-encoded string, or a string.
      private def arr_or_str_prop(desc : String) : JSON::Any
        unionprop(desc, [array_schema(type_schema("string")), type_schema("string")])
      end

      # `ws_out_messages` / `send_websocket`'s `messages`. A plain string stays a plain TEXT
      # frame and always will: the moment a marker prefix meant something, a payload starting
      # with it would become unsendable, and being able to send the bytes you typed is P0 here.
      # Everything else is opt-in — the object form for a caller building JSON, and the same
      # `key=value` spec `gori run repeater send --message-frame` takes for a caller writing a
      # string. Both exist because opcode 1 / FIN=1 / RSV=0 / masked / honest-length was the
      # ONLY frame this argument could ever produce.
      private def ws_out_messages_prop(desc : String? = nil) : JSON::Any
        d = desc || "outbound WebSocket messages"
        d += ". A string is TEXT frames, one per line, always. An array holds one frame per entry: a " \
             "string is TEXT; for others, an object {opcode, text|payload_base64|payload_hex, fin, rsv, mask, " \
             "mask_key, declared_len} or a spec string [\"opcode=ping,text=hi\"] (opcode=text|bin|cont|close|" \
             "ping|pong|0-15, fin=0|1, rsv=0-7, mask=0|1, mask_key=<hex>, len=<declared length>, " \
             "one of hex=|b64=|text=; text= runs to the end). declared_len/len sets the length " \
             "header independently of the payload"
        JSON.parse(%({"description":#{d.to_json},"oneOf":) +
                   %([{"type":"array","items":{"oneOf":[{"type":"string"},{"type":"object"}]}},{"type":"string"}]}))
      end

      # The EXACT HPACK field list for a field-native h2 send (`send_request` h2_fields). An
      # array of `[name, value]` two-element string arrays; a leading colon marks a
      # pseudo-header, and NOTHING is normalized — the shapes h1 head text cannot carry (a
      # duplicate/out-of-order/unknown pseudo, a `:scheme` disagreeing with the connection,
      # `:protocol`, a leading-space value) are exactly what this expresses.
      private def h2fieldsprop : JSON::Any
        desc = "field-native HTTP/2: the exact ordered HPACK field list as [name, value] " \
               "pairs, e.g. [[\":method\",\"GET\"],[\":path\",\"/\"],[\":scheme\",\"https\"]," \
               "[\":authority\",\"host\"]]. Sent verbatim — pseudo-headers, duplicates, order, " \
               "case and leading spaces are all preserved. Forces http2 (or http3); url still sets the " \
               "dial origin. Body via `body` (UTF-8) or `body_base64`."
        JSON.parse(%({"type":"array","description":#{desc.to_json},) +
                   %("items":{"type":"array","items":{"type":"string"},"minItems":2,"maxItems":2}}))
      end

      # Accepts a JSON object directly or a JSON-encoded string (LLM clients vary).
      private def jsonprop(desc : String) : JSON::Any
        unionprop(desc, [type_schema("object"), type_schema("string")])
      end

      # Build composite properties without encoding and parsing their descriptions.
      # Each call owns its fields so profile filtering and aliases cannot share mutations.
      private def type_schema(type : String) : JSON::Any
        JSON::Any.new({"type" => JSON::Any.new(type)})
      end

      private def array_schema(items : JSON::Any) : JSON::Any
        schema = type_schema("array")
        schema.as_h["items"] = items
        schema
      end

      private def arrayprop(desc : String, item_type : String) : JSON::Any
        schema = prop("array", desc)
        schema.as_h["items"] = type_schema(item_type)
        schema
      end

      private def unionprop(desc : String, alternatives : Array(JSON::Any)) : JSON::Any
        JSON::Any.new({"description" => JSON::Any.new(desc), "oneOf" => JSON::Any.new(alternatives)})
      end

      # Hundreds of properties share this shape. Keep their original strings
      # and let the catalogue builder escape them once on output.
      private def prop(type : String, desc : String) : JSON::Any
        JSON::Any.new({"type" => JSON::Any.new(type), "description" => JSON::Any.new(desc)})
      end

      # Collects a tool's input-schema properties + required list.
      class SchemaBuilder
        getter properties = [] of {String, JSON::Any}
        getter required = [] of String
        getter one_of = [] of Array(String)

        def field(name : String, schema : JSON::Any, required : Bool = false) : Nil
          @properties << {name, schema}
          @required << name if required
        end

        # The handler refuses a call that names none of `names` (see `tool`). Declared after
        # their fields, so a misspelled name fails the first tools/list.
        def requires_one_of(*names : String) : Nil
          names.each { |n| raise "internal: one-of argument '#{n}' is not a declared field" unless @properties.any? { |(pname, _)| pname == n } }
          @one_of << names.to_a
        end
      end
    end
  end
end
