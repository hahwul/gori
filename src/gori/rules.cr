require "./env"
require "./process_hook"
require "./rule_set_change"
require "./proxy/head_rewriter"
require "./proxy/codec/http1"
require "./proxy/codec/content_decode"
require "./ascii_bytes"
require "./rules/host_glob"
require "./rules/stub"
require "./rules/map_local"
require "./rules/mock_from_flow"
require "./rules/presets"
require "./store"
require "./store/safe_regexp"
require "./json_spans"

module Gori
  # The Match&Replace lens (the "Rewriter" tab): rewrites of request/response messages
  # applied in flight. A rule either REPLACES text (literal substring or regex with
  # $1/\1 capture groups) in the HEAD (request/status line + headers) or BODY (the
  # entity), or performs a header operation by NAME (add / set / remove). Rules can be
  # scoped to a host glob. Human-configured (P4).
  #
  # A rule is persisted in one of TWO places, and which one is part of its identity
  # (`Store::RuleScope`): a PROJECT rule is a `match_rules` row, a GLOBAL rule lives in
  # settings.json and applies in every project. `Rules.merged` folds both into the one ordered
  # list everything below this line reads — globals first, then the project's own — so no
  # rewrite path, preview or count has to know a rule's scope at all. Only the editing half
  # does, which is why every mutator takes the {id, scope} PAIR: the two stores number their
  # rules independently, so an id alone names two different rules.
  #
  # Global-first is the standing-policy-then-local-layer order `Env.effective_vars` and
  # `Probe.custom_rules` already use: a global rule is what the operator wants on every
  # engagement, a project rule refines the traffic in front of them today.
  #
  # One instance is SHARED between the proxy fibers (which call `rewrite_*` on every
  # message) and the TUI (which edits the rule set). A Mutex guards the rule snapshot so
  # an edit can never tear a concurrent rewrite.
  class Rules < Proxy::HeadRewriter
    # Why a `$NAME` in a replacement stopped its rule from applying, and which name did it.
    #
    # `substitute` has TWO refusals and they mean opposite things — "declared but no value
    # yet" and "there IS a value and the head cannot carry it" — and they used to share one
    # `nil`. `report_unbound` only ever understood the first: it computes
    # `Env.unbound(rule.replacement)` and returns when that is empty, and a BOUND name is by
    # definition not unbound. So the boundary refusal fired in total silence — no header on the
    # wire, no event, no log line, no advisory, no status — and every head-scoped injection rule
    # in the project simply ceased to exist the moment an origin minted a cookie with a stray
    # CR in it. That is the origin disarming the operator's test setup invisibly, which is why
    # the two now carry their reason and their key instead of a shared nil.
    private enum Refusal
      Unbound  # declared by an enabled extract rule, no value yet
      Boundary # bound, and the value carries CR/LF/NUL — see `forges_boundary?`
      # A BARE `$NAME` under the namespaced grammar, where NAME is an env var, a declared binding
      # or a name a session slot claims. See `bare_spelling_at`.
      BareSpelling
      # A `json_set` value that is not one JSON value once its `$NAME`s resolved (#1599).
      NotJson
    end

    # The key travels with the reason because the event has to name it: a replacement holding
    # several `$NAME`s makes "the value carries CR" actionable only if it says whose. `ns` rides
    # along for the one refusal whose remedy is a SPELLING: the message has to name the namespace
    # the operator should write, and only the refusal site knows which table held the name.
    private record Refused, reason : Refusal, key : String, ns : Env::Namespace? = nil

    # A rule that claimed a message and was not applied, with the reason its event row gives.
    record Skipped, rule : Store::MatchRule, reason : String

    # Set (to an empty list) by a caller that reports to someone who does not read the event
    # feed; filled by the same reports, so the two cannot give different reasons.
    property skipped : Array(Skipped)? = nil

    def initialize(@store : Store, @rules : Array(Store::MatchRule))
      @mutex = Mutex.new
      @stub_bodies = RuleStubBodyCache.new
      # `respond: dir` roots, resolved to their realpath once rather than per request (the
      # proxy fiber pays for every filesystem call). Cleared by `adopt` like `@stub_bodies`, and
      # by every `reload`.
      @dir_roots = {} of String => String
      @dir_roots_mutex = Mutex.new
      # Lock-free fast-path flags: rewrite_* run on EVERY message, but the common case
      # is no rule for that side/part. These let the hot path skip the mutex + select-
      # array allocation entirely when nothing would match. The head counts gate the head
      # rewrite (replace-head AND the header ops, which all act on the head), split PER
      # DIRECTION like the body counts so a request-only rule doesn't tax every response
      # (and vice versa); the host- and direction-scoped body gates decide whether ClientConn
      # buffers a particular message.
      @req_head_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Request, part: Store::RulePart::Head))
      @resp_head_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Response, part: Store::RulePart::Head))
      @req_body_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Request, part: Store::RulePart::Body))
      @resp_body_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Response, part: Store::RulePart::Body))
      # The WS pair (#500). Same job as the body counts and for the same reason: they gate
      # whether `WS::Relay` buffers a message at all, so a socket with no WS rule stays on
      # the byte-exact streaming pump. Request ⇒ "out" (client→server), Response ⇒ "in".
      @ws_out_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Request, part: Store::RulePart::Ws))
      @ws_in_count = Atomic(Int32).new(active_count(@rules, Store::RuleTarget::Response, part: Store::RulePart::Ws))
      # Short-circuit rules get their OWN gate and are excluded from all four counts above.
      # A stub rule is stored request/head like a header op, so it would otherwise inflate
      # @req_head_count and make every request head pay the mutex + select for a rule that
      # rewrites nothing — and `apply` would then have to skip it anyway, because its
      # `replacement` is a whole HTTP response and gsub'ing that into live traffic is exactly
      # the silent corruption the count exists to avoid.
      @short_circuit_count = Atomic(Int32).new(stub_count(@rules))
      # Pre-merged `$KEY` snapshot for `replacement_for`, invalidated by revision rather
      # than rebuilt per message — see `subst_snapshot`.
      @subst_snap = nil.as(SubstSnapshot?)
      @subst_env_rev = 0_u32
      @subst_binding_rev = 0_u64
      # Rules already reported as blocked on an unbound binding, at that binding revision.
      # Keyed by {scope, id}, not id: the global library and the project table number their
      # rules independently, so a bare id would let a global rule's report silence a project
      # rule's — and the operator would be told about one of two rules that stopped applying.
      @unbound_reported = Set({Store::RuleScope, Int64}).new
      @unbound_reported_rev = 0_u64
      # A PEER's change to this snapshot, waiting to be announced (#772). Written only by
      # `reload` — never by the private `refresh` the local editing methods call — which is what
      # makes the operator's own edits silent without a flag threaded through all seven of them.
      @pending_peer_change = nil.as(RuleSetChange?)
      # What was already said about each {scope, id}'s hook — see `report_hook_failure`.
      @hook_reported = {} of {Store::RuleScope, Int64} => HookReport
      @revision = 0_u32
    end

    # The failures one rule's hook has been reported for, and when the last one was.
    private record HookReport, keys : Set(String), at : Time::Instant

    # Moves when the rule set this object applies does, and only then, so a surface can keep
    # what it drew from the rules until they change.
    getter revision : UInt32

    # Whether this rule is a live REWRITE rule for {target, part} — the ONE shape test the
    # counts, the per-host gates and `apply`'s own select all share. A nil `target` asks about
    # both sides.
    #
    # `op.header? && !part.head?` is the clause that has to be here rather than only in
    # `apply`. A header op names a header, so it can only act on a head, and every CRUD
    # surface forces that shape (`normalize_shape`) — but a hand-edited settings.json is a
    # supported way to write a global rule, and `parse_rewriter_rules` clamps the four enum
    # fields INDEPENDENTLY, so `{op: set_header, part: ws}` used to parse. `apply` filtered
    # it out, and the counts did not: the rule landed in `@ws_out_count`, which is what
    # decides whether `WS::Relay` keeps its byte-exact pump — so a rule that can never fire
    # took every message on that socket off frame-exact forwarding (P7). `part: body` is the
    # same defect one notch louder: it made `rewrites_body_for_host?` true, which downgraded
    # every matching host from HTTP/2 (`tls/tunnel.cr`). Counting on the same predicate
    # that applies is what keeps "a rule is live" from meaning two different things.
    private def rewrites?(rule : Store::MatchRule, target : Store::RuleTarget?,
                          part : Store::RulePart) : Bool
      rule.active? && rule.op.rewrite? && !rule.pattern.empty? && rule.part == part &&
        !(rule.op.header? && !part.head?) && !(rule.op.json? && part.head?) &&
        (target.nil? || rule.target == target)
    end

    # Count enabled, non-empty-pattern REWRITE rules matching an optional target + a part.
    # Short-circuit rules are never counted here — see `stub_count`.
    private def active_count(rules : Array(Store::MatchRule), target : Store::RuleTarget? = nil,
                             *, part : Store::RulePart) : Int32
      rules.count { |r| rewrites?(r, target, part) }
    end

    # Count enabled short-circuit rules whose stub is usable. A rule with an unparseable head
    # is counted anyway: it MUST still short-circuit (fail closed — see `stub_for`), because
    # falling through would send a request the operator declared contained.
    private def stub_count(rules : Array(Store::MatchRule)) : Int32
      rules.count { |r| r.active? && r.op.short_circuit? && !r.pattern.empty? }
    end

    def self.load(store : Store) : Rules
      new(store, merged(store))
    end

    # Every rule that applies in `store`'s project, in apply order: the global library first
    # (settings.json order), then this project's own rows (`position` order).
    #
    # A global rule arrives carrying its EFFECTIVE state — its own default unless this project
    # overrode it — so `enabled?` means the same thing for both scopes and the hot path never
    # consults the override map. `overridden?` rides along for the list row to mark; nothing
    # below this method reads it.
    def self.merged(store : Store) : Array(Store::MatchRule)
      overrides = store.rewriter_overrides
      out = Settings.rewriter_rules.map do |r|
        if (ov = overrides[r.id]?).nil?
          r.to_rule
        else
          r.to_rule(enabled: ov, overridden: true)
        end
      end
      out.concat(store.match_rules)
      out
    end

    # A copy of the current rules (for the editor UI).
    def rules : Array(Store::MatchRule)
      @mutex.synchronize { @rules.dup }
    end

    # The lens is doing something iff at least one rule is enabled.
    def active? : Bool
      @mutex.synchronize { @rules.any?(&.active?) }
    end

    def enabled_count : Int32
      @mutex.synchronize { @rules.count(&.active?) }
    end

    # --- editing (persists, then refreshes the snapshot) ---------------------

    # `scope` picks the STORE the new rule lands in — this project's table, or the global
    # library every project reads. A global rule is created ENABLED, like a project one: "add"
    # means the same thing in both scopes, and the surfaces that create one say where it went.
    def add(target : Store::RuleTarget, part : Store::RulePart, pattern : String, replacement : String,
            op : Store::RuleOp = Store::RuleOp::Replace, match_kind : Store::MatchKind = Store::MatchKind::Literal,
            name : String = "", host : String = "", body_file : String = "",
            scope : Store::RuleScope = Store::RuleScope::Project, enabled : Bool = true,
            respond : Store::RespondKind = Store::RespondKind.implied(body_file),
            respond_args : String = "") : Bool
      create(target, part, pattern, replacement, op, match_kind, name, host, body_file,
        scope: scope, enabled: enabled, respond: respond, respond_args: respond_args) != 0
    end

    # `add`, answering the new rule's ID rather than only whether the write committed (0 = it
    # did not, the same "did it land" contract `Store#insert_rule` has). The headless surfaces
    # ECHO that id back — `gori run rewriter add` prints it, MCP's `create_rule` returns it —
    # and having to re-find the row by its fields afterwards would pick the wrong twin among
    # duplicates. Everything else about the two is identical, which is the point: there is one
    # write path, so the shape normalization, the commit answer and the audit line below cannot
    # differ between a rule an operator typed in the TUI and one an agent created.
    def create(target : Store::RuleTarget, part : Store::RulePart, pattern : String, replacement : String,
               op : Store::RuleOp = Store::RuleOp::Replace, match_kind : Store::MatchKind = Store::MatchKind::Literal,
               name : String = "", host : String = "", body_file : String = "",
               scope : Store::RuleScope = Store::RuleScope::Project, enabled : Bool = true,
               respond : Store::RespondKind = Store::RespondKind.implied(body_file),
               respond_args : String = "") : Int64
      return 0_i64 unless savable?(pattern, host)
      target, part = normalize_shape(op, target, part)
      respond, respond_args, body_file = Rules.normalize_respond(op, respond, respond_args, body_file)
      # Both writers already answered — a global add returns the new id (0 = not written),
      # a project add the same through `insert_rule`'s `exec_task`. This threw it away, so a
      # surface printed "rule duplicated" (or silently closed its overlay having "added" the
      # rule) over a write the store dropped. A rewrite rule can be the operator's control —
      # stripping an Authorization header, redacting a token before it leaves — so a silently
      # absent one is not cosmetic. Mirrors `remove` below: true means COMMITTED.
      new_id =
        if scope.global?
          Settings.add_rewriter_rule(target.label, part.label, pattern, replacement, op.label,
            match_kind.label, name, host, body_file, enabled,
            respond: respond.label, respond_args: respond_args)
        else
          @store.insert_rule(target, part, pattern, replacement, op, match_kind, name, host, enabled,
            body_file: body_file, respond: respond.label, respond_args: respond_args)
        end
      ok = new_id != 0
      refresh
      # A rewrite rule can be the operator's control — stripping an Authorization header,
      # redacting a token before it leaves — so who installed one belongs in the audit trail
      # beside the scope rules. WHAT it matches deliberately does not; see `rule_phrase`.
      ConfigLog.record(@store, "rule_add", "#{Rules.scope_word(scope)} rewrite rule added — #{Rules.rule_phrase(new_id, name, target, part)}") if ok
      ok ? new_id : 0_i64
    end

    # Install every rule of a preset (#821) through the SAME `create` path manual authoring uses
    # (P1) — no private write path, so an installed rule is an ordinary rule the moment it
    # lands: visible in the list, editable, disable-able, deletable (P4). Returns the ids of
    # the preset's rules that committed (#1682: a headless surface echoes them); the caller
    # reports them, so a preset added a second time
    # duplicates VISIBLY (each row carries the preset's name) rather than silently. `scope`
    # picks the store exactly as `add` does, and `enabled` lets a surface install a preset
    # switched off for the operator to review before it touches traffic.
    def add_preset(preset : RulePresets::Preset,
                   scope : Store::RuleScope = Store::RuleScope::Project,
                   enabled : Bool = true) : Array(Int64)
      ids = [] of Int64
      preset.rules.each do |spec|
        id = create(spec.target, spec.part, spec.pattern, spec.replacement,
          spec.op, spec.match_kind, spec.name, host: "", body_file: "",
          scope: scope, enabled: enabled)
        ids << id unless id == 0
      end
      ids
    end

    def update(id : Int64, target : Store::RuleTarget, part : Store::RulePart, pattern : String, replacement : String,
               op : Store::RuleOp = Store::RuleOp::Replace, match_kind : Store::MatchKind = Store::MatchKind::Literal,
               name : String = "", host : String = "", body_file : String = "",
               scope : Store::RuleScope = Store::RuleScope::Project,
               respond : Store::RespondKind? = nil, respond_args : String? = nil) : Bool
      existing = rules.find { |r| r.id == id && r.scope == scope }
      return false unless existing && !existing.inert?
      return false unless savable?(pattern, host)
      target, part = normalize_shape(op, target, part)
      # nil KEEPS the rule's own sub-kind: a caller that predates #1237 (or simply does not
      # speak of it) must not turn a dir or fault rule back into an inline stub by omission.
      respond, respond_args, body_file = Rules.normalize_respond(op, respond || existing.respond,
        respond_args || existing.respond_args, body_file)
      respond_label = respond.label
      # A rule that is not a short-circuit before or after never reads its respond fields, so
      # the edit writes back what is stored, RAW: an unknown label (a newer gori's) has only an
      # enum fallback here, and a fallback is a projection, never permission to rewrite it.
      unless op.short_circuit? || existing.op.short_circuit?
        respond_label = existing.unknown_respond || existing.respond.label
        respond_args = existing.respond_args
      end
      ok =
        if scope.global?
          Settings.update_rewriter_rule(id, target.label, part.label, pattern, replacement,
            op.label, match_kind.label, name, host, body_file,
            respond: respond_label, respond_args: respond_args)
        else
          @store.update_rule(id, target, part, pattern, replacement, op, match_kind, name, host,
            body_file, respond: respond_label, respond_args: respond_args)
        end
      refresh
      ConfigLog.record(@store, "rule_update", "#{Rules.scope_word(scope)} rewrite rule changed — #{Rules.rule_phrase(id, name, target, part)}") if ok
      ok
    end

    # A pattern to match on, and a host glob that can match (`Rules.host_error`).
    private def savable?(pattern : String, host : String) : Bool
      !pattern.empty? && Rules.host_error(host).nil?
    end

    # How an audit line names a rewrite rule — by IDENTITY, never by the bytes it matches or
    # writes.
    #
    # An earlier version logged the `pattern` and withheld only the `replacement`, on the theory
    # that the replacement is where a pasted secret lands. That is backwards for the case this
    # feature exists to make auditable: a redaction rule — the motivating example, stripping an
    # Authorization token before it leaves — puts the TOKEN in the pattern and a harmless
    # placeholder in the replacement. Logging either half can leak, so the line carries neither.
    #
    # `id` is what remains identifiable: stable, meaningless on its own, and the number the
    # Rewriter tab can be cross-referenced against. `name` when the operator gave one.
    def self.rule_phrase(id : Int64, name : String?, target : Store::RuleTarget, part : Store::RulePart) : String
      label = (name && !name.empty?) ? "#{name.inspect} " : ""
      "#{label}##{id} (#{target.label}/#{part.label})"
    end

    def self.rule_phrase(rule : Store::MatchRule) : String
      label = rule.name.empty? ? "" : "#{rule.name.inspect} "
      target = rule.unknown_target.try(&.inspect) || rule.target.label
      part = rule.unknown_part.try(&.inspect) || rule.part.label
      "#{label}##{rule.id} (#{target}/#{part})"
    end

    def self.scope_word(scope : Store::RuleScope) : String
      scope.global? ? "global" : "project"
    end

    # Move a rule to the OTHER scope, keeping its fields and its state in this project. Not an
    # edit of one row but a re-home: the rule is written into the destination store and dropped
    # from the source, so promoting a project rule to global makes it appear in every other
    # project and demoting a global one takes it out of them.
    #
    # Ordered destination-first and refuses if the write does not commit, so a failure leaves
    # the rule where it was rather than deleting it into nowhere. A global rule that this
    # project had overridden loses the override with the rule (there is nothing left to
    # disagree with) — its EFFECTIVE state here is what the project rule inherits, because that
    # is the state the operator is looking at when they press the key.
    #
    # The half the ordering does NOT cover on its own is the second step failing: the copy is
    # committed in the destination and the source store then refuses the delete, which leaves
    # the rule in BOTH scopes — `merged` lists it twice and the proxy applies it twice, while
    # both callers say "the rule is unchanged". So the copy is undone before returning false.
    # The undo targets the store that just accepted a write rather than the one that just
    # refused, so it is far likelier to land; it is still best-effort, and if it too fails the
    # duplicate stands, which is why the id is kept rather than the copy re-found by fields
    # (that would pick the wrong twin).
    def set_scope(rule : Store::MatchRule, to : Store::RuleScope) : Bool
      return false if rule.inert? || rule.scope == to
      # `rule` is a snapshot. A global one may have gained a key a newer gori wrote since, and
      # the copy below carries only the fields this binary knows while the delete then drops
      # the original — so ask the file, as `Settings.move_rewriter_rule` does.
      if rule.scope.global?
        Settings.reload_rewriter_from_disk
        if Settings.rewriter_rule_inert?(rule.id)
          refresh
          return false
        end
      end
      copy_id =
        if to.global?
          Settings.add_rewriter_rule(rule.target.label, rule.part.label, rule.pattern,
            rule.replacement, rule.op.label, rule.match_kind.label, rule.name, rule.host,
            rule.body_file, rule.enabled?, respond: rule.respond.label, respond_args: rule.respond_args)
        else
          @store.insert_rule(rule.target, rule.part, rule.pattern, rule.replacement, rule.op,
            rule.match_kind, rule.name, rule.host, rule.enabled?, body_file: rule.body_file,
            respond: rule.respond.label, respond_args: rule.respond_args)
        end
      return false if copy_id == 0
      # `log: false` — see `remove_rule`. Either half failing rolls the other back, so nothing
      # is recorded until the move as a whole has happened.
      unless remove_rule(rule.id, rule.scope, log: false)
        to.global? ? Settings.delete_rewriter_rule(copy_id) : @store.delete_rule(copy_id)
        refresh
        return false
      end
      refresh
      ConfigLog.record(@store, "rule_move",
        "rewrite rule moved #{Rules.scope_word(rule.scope)} ──► #{Rules.scope_word(to)} — " \
        "#{Rules.rule_phrase(copy_id, rule.name, rule.target, rule.part)}")
      true
    end

    # The {target, part} an op can actually have. Header ops are head-only; a short-circuit
    # rule is additionally request-only, because it matches a request and there is no response
    # to match against — the request never gets sent. Forced here (and mirrored by the CLI /
    # MCP / TUI surfaces) so a rule can never be persisted in a shape the proxy would ignore.
    #
    # `part: ws` + a header op is REFUSED by the CLI and MCP surfaces (`gori run rewriter`,
    # `create_rule`/`update_rule`) instead of arriving here, because this coercion would
    # silently move the rule off WebSocket messages and onto HTTP heads — a different
    # protocol, not a narrower shape. The TUI cannot produce the pair at all: its `part:` row
    # draws "n/a" the moment a header op is selected.
    # Why this rule's command cannot be run, or nil when it can — the ONE validator all three
    # CRUD surfaces call (`gori run rewriter`, the MCP `create_rule`/`update_rule`, the TUI
    # editor's Save row) so a pipe rule can never be persisted in a shape the proxy would
    # silently skip. Answers nil for every other op, which is what lets the surfaces call it
    # unconditionally.
    #
    # It checks the SPELLING, not the command: whether the file exists and is executable is
    # deliberately not asked here, because a hook may legitimately be installed later, live on
    # a path this process cannot stat, or be resolved through the operator's own PATH at exec
    # time. A wrong path is a run-time failure with a notice (`ProcessHook::Result#failure`); an
    # unparseable argv is a rule that could never run at all.
    def self.pipe_argv_error(op : Store::RuleOp, replacement : String) : String?
      return nil unless op.pipe?
      out = ProcessHook.parse_argv(replacement)
      out.is_a?(String) ? out : nil
    end

    # Why a `json_set`/`json_remove` rule could never apply, or nil — the `pipe_argv_error` of
    # the JSON ops (#1599), called by all three CRUD surfaces. A head is refused, not coerced:
    # it would move the rule to a different part than the one asked for. A value carrying a
    # `$NAME` is judged at apply time, once the name has resolved.
    def self.json_rule_error(op : Store::RuleOp, part : Store::RulePart, pattern : String,
                             replacement : String) : String?
      return nil unless op.json?
      return "#{op.label} edits a JSON body or WebSocket message, not a head — use part body or ws" if part.head?
      steps = JsonPath.parse(pattern)
      return steps if steps.is_a?(String)
      return "the JSON path must name a member or an element, not the whole document" if steps.empty?
      return nil if op.json_remove? || JsonSpans.valid?(replacement.to_slice)
      prefix = Settings.env_prefix
      return nil if !prefix.empty? && replacement.includes?(prefix)
      "the value must be one JSON value — quote a string (\"admin\"), or write true, 42, {\"a\":1}"
    end

    def self.normalize_shape(op : Store::RuleOp, target : Store::RuleTarget,
                             part : Store::RulePart) : {Store::RuleTarget, Store::RulePart}
      return {Store::RuleTarget::Request, Store::RulePart::Head} if op.short_circuit?
      {target, op.header? ? Store::RulePart::Head : part}
    end

    private def normalize_shape(op : Store::RuleOp, target : Store::RuleTarget,
                                part : Store::RulePart) : {Store::RuleTarget, Store::RulePart}
      Rules.normalize_shape(op, target, part)
    end

    # The {respond, respond_args, body_file} a rule can actually have (#1237) — `normalize_shape`'s
    # twin for the short-circuit sub-kind. Every other op reads none of the three, so an op
    # changed away from `short_circuit` drops them rather than carrying a dir path or a fault
    # kind it would silently resurrect if switched back. A `dir` or `file` path is made absolute
    # here (`~` included), once, for every surface: the proxy resolves it at request time from
    # its own working directory, which is not the directory the operator typed it in.
    def self.normalize_respond(op : Store::RuleOp, respond : Store::RespondKind, respond_args : String,
                               body_file : String) : {Store::RespondKind, String, String}
      return {Store::RespondKind::Inline, "", ""} unless op.short_circuit?
      body_file = File.expand_path(body_file, home: true) if (respond.dir? || respond.file?) && !body_file.empty?
      {respond, respond_args, body_file}
    end

    # False when the write did NOT commit (store busy, locked or closing) — the rule is still
    # there and still rewriting live traffic. The store has always answered this; it was
    # discarded here, so the TUI reported "rule deleted" for a rollback while the headless
    # surfaces (`mcp/tools/rules.cr`, `cli/run/rewriter.cr`) refused to. It means COMMITTED,
    # not "a row existed", which is the store's own contract.
    def remove(id : Int64, scope : Store::RuleScope = Store::RuleScope::Project) : Bool
      remove_rule(id, scope, log: true)
    end

    # `log: false` is for `set_scope`, which MOVES a rule by copying it and then deleting the
    # original. That delete is half of one act, not a removal: logging it would put "rule
    # removed" in the audit trail for a rule that still exists — in the other scope — and the
    # move itself would never be recorded at all. `set_scope` emits its own event once BOTH
    # halves have succeeded.
    private def remove_rule(id : Int64, scope : Store::RuleScope, log : Bool) : Bool
      # Named BEFORE the delete — `refresh` below leaves nothing to name it with.
      doomed = rules.find { |r| r.id == id && r.scope == scope }
      ok =
        if scope.global?
          # Drop this project's disagreement with it too, so a later rule that inherits the id
          # cannot inherit the override — belt to the monotonic counter's braces.
          #
          # Only once the rule is actually gone, though. `delete_rewriter_rule` answers false
          # for two different reasons and they want opposite handling here:
          #
          #   no such rule        — nothing left to disagree with, so the stale override is
          #                         swept (this is the case the sweep was written for)
          #   settings not saved  — the rule is still in the library on disk, and clearing the
          #                         override would drop this project back to the library's
          #                         default: a rule the operator switched OFF here turns back
          #                         ON, resuming a live traffic rewrite nobody asked for
          #
          # Which one it was has to be captured BEFORE the call. `delete_rewriter_rule` drops
          # the rule from the in-memory list and only then saves, so asking afterwards reports
          # "gone" for both — it cannot tell them apart.
          existed = Settings.rewriter_rules.any? { |r| r.id == id }
          deleted = Settings.delete_rewriter_rule(id)
          @store.clear_rewriter_override(id) if deleted || !existed
          deleted
        else
          @store.delete_rule(id)
        end
      refresh
      if log && ok && (r = doomed)
        ConfigLog.record(@store, "rule_remove", "#{Rules.scope_word(scope)} rewrite rule removed — #{Rules.rule_phrase(r)}")
      end
      ok
    end

    # False when the write did NOT commit; see `remove`. A missing rule is `false` too — there
    # was nothing to toggle, so claiming a state change would be just as wrong.
    #
    # For a GLOBAL rule this writes THIS PROJECT's override, never the rule: `x` in the
    # Rewriter list means "not here" / "yes here", which is the disagreement an engagement
    # has with a standing policy. Changing the policy itself is `toggle_default`, a separate
    # gesture, because it reaches into every other project.
    def toggle(id : Int64, scope : Store::RuleScope = Store::RuleScope::Project) : Bool
      rule = rules.find { |r| r.id == id && r.scope == scope }
      return false unless rule
      set_enabled(id, !rule.enabled?, scope)
    end

    # The ABSOLUTE form of `toggle` — "make it this", not "flip it" — which is what a headless
    # surface is given (`gori run rewriter enable 3`, MCP `set_rule_enabled{enabled}`) where the
    # TUI has a keypress. Both spellings land here, so the override disposition, the commit
    # answer and the audit line cannot differ between them.
    def set_enabled(id : Int64, enabled : Bool, scope : Store::RuleScope = Store::RuleScope::Project) : Bool
      rule = rules.find { |r| r.id == id && r.scope == scope }
      return false unless rule
      # Turning an inert row ON would claim it is usable, even though this binary still cannot
      # interpret its grammar. Turning it OFF is safe and preserves the unsupported labels.
      return false if enabled && rule.inert?
      ok =
        if scope.global?
          set_effective(id, enabled)
        else
          @store.set_rule_enabled(id, enabled)
        end
      refresh
      # Enabling and disabling is the same act as installing and removing, as far as what
      # actually rewrites traffic is concerned.
      state = enabled ? "enabled" : "disabled"
      ConfigLog.record(@store, "rule_toggle", "#{Rules.scope_word(scope)} rewrite rule #{state} — #{Rules.rule_phrase(rule)}") if ok
      ok
    end

    # Flip a GLOBAL rule's DEFAULT — the state every project without an override follows.
    # Returns false for a project rule (which has no default to flip) and for an unknown id.
    def toggle_default(id : Int64) : Bool
      rule = Settings.rewriter_rules.find { |r| r.id == id }
      return false unless rule
      set_default(id, !rule.enabled)
    end

    # The absolute form of `toggle_default`, for the same reason `set_enabled` exists.
    #
    # Audited for the reason `set_enabled` is — "enabling and disabling is the same act as
    # installing and removing, as far as what actually rewrites traffic is concerned" — and
    # this is the LOUDER of the two: `set_enabled` writes one project's disagreement, this
    # moves the standing policy every project without one follows. It was the only mutator on
    # this class that recorded nothing, so the one gesture that reaches outside the engagement
    # was the one the audit trail could not see. The line names the project it was made from
    # (there is no other store to write it to) and says the change is not confined to it.
    def set_default(id : Int64, enabled : Bool) : Bool
      rule = Settings.rewriter_rules.find { |r| r.id == id }
      return false unless rule
      return false if enabled && rule.inert?
      ok = Settings.set_rewriter_rule_enabled(id, enabled)
      refresh
      if ok
        r = rule.to_rule
        ConfigLog.record(@store, "rule_toggle",
          "global rewrite rule #{enabled ? "enabled" : "disabled"} by default in every project — " \
          "#{Rules.rule_phrase(r)}")
      end
      ok
    end

    # Make a global rule effectively `enabled` HERE. When the wanted state is the rule's own
    # default the override is REMOVED rather than pinned to it: a project that toggled a rule
    # off and back on goes back to FOLLOWING the library, so a later change to the default
    # still reaches it. Pinning would silently freeze this project at today's answer.
    private def set_effective(id : Int64, enabled : Bool) : Bool
      rule = Settings.rewriter_rules.find { |r| r.id == id }
      return false unless rule
      rule.enabled == enabled ? @store.clear_rewriter_override(id) : @store.set_rewriter_override(id, enabled)
    end

    # Move a rule one slot up (dir < 0) / down (dir > 0) in the applied order, WITHIN its own
    # scope. The scope boundary is not a position: every global rule applies before every
    # project one, so "past the end of the global block" means "become a project rule", which
    # is `set_scope`'s job and a different decision.
    #
    # False when nothing moved — an unknown rule, an edge of its own block, or a reorder the
    # backing store refused — so the caller can leave the cursor on the rule instead of walking
    # it across a swap that never happened. Precedence decides which of two rules that touch the
    # same header wins, so reporting a reorder that did not reach disk leaves the operator
    # believing an order that reverts at next start.
    def move(id : Int64, dir : Int32, scope : Store::RuleScope = Store::RuleScope::Project) : Bool
      snapshot = rules
      rule = snapshot.find { |r| r.id == id && r.scope == scope }
      return false unless rule && !rule.inert?
      scoped = snapshot.select { |r| r.scope == scope }
      i = scoped.index { |r| r.id == id }
      return false unless i
      j = i + (dir < 0 ? -1 : 1)
      return false if j < 0 || j >= scoped.size
      target = scoped[j]
      return false if target.inert?
      ok = scope.global? ? Settings.move_rewriter_rule(id, dir) : @store.move_rule(id, dir)
      refresh
      ok
    end

    # Re-read the snapshot (e.g. after an external MCP / other-instance edit). Same work
    # `refresh` does, exposed so the Rewriter tab can pull external changes on enter.
    #
    # "External" here means the project DB and this process's own global library. A global rule
    # another gori PROCESS wrote is not picked up: that would mean re-reading settings.json,
    # and `Settings.load` replaces every section from disk — including ones this process has
    # changed but not saved yet. Same reach the Decoder's chain library has always had.
    # A peer's edit is also RECORDED here for the operator (#772). The split that makes this
    # correct is the one that already existed: every local edit in this process goes through the
    # private `refresh` (`add`, `update`, `set_scope`, `remove`, `toggle`, `toggle_default`,
    # `move` all call it after their own write), and only a peer adoption or a re-read reaches
    # this method. So "was it mine?" is answered by WHICH METHOD RAN, not by a flag a future
    # mutator could forget to pass.
    #
    # Recorded rather than returned because the re-readers must not be able to eat it: the
    # Rewriter tab's `on_enter` and its `r` key both land here, and a peer's change adopted by one
    # of those is still owed an announcement. The drain takes it whenever it next runs.
    #
    # The comparison is over the MERGED array, which is what makes a peer's `toggle_default` on a
    # global rule THIS project overrides correctly silent — the effective `enabled?` this session
    # rewrites with never moved, so nothing on its wire did either.
    #
    # `announce: false` is for a LOCAL change that has to come in through the front door anyway —
    # the factory reset, which wipes the global library out from under the snapshot.
    #
    # A rule set equal to the one held is left alone. The TUI's tick lands here ~1.3 times a
    # second while anything commits, own captures included, and adopting an identical list wiped
    # `@hook_reported` each time: a broken hook then wrote one `hook_failed` row per tick, each
    # of them the commit that caused the next.
    def reload(announce : Bool = true) : Nil
      before = @mutex.synchronize { @rules }
      after = Rules.merged(@store)
      # No rule has to change for a `respond: dir` root to be a symlink pointing elsewhere now.
      return @dir_roots_mutex.synchronize { @dir_roots.clear } if after == before
      adopt(after)
      return unless announce
      # The `executes` predicate is what makes a peer's `pipe` rule announce louder than a peer's
      # `replace` rule — see `RuleSetChange`. `enabled?` is part of it because a disabled pipe
      # rule forks nothing; it is a row, not a hook.
      # `serves_files` does the same for a map-local rule (#1237), which answers the operator's
      # own browser with files off this machine's disk.
      return unless change = RuleSetChange.between(before, after,
                      ->(r : Store::MatchRule) { {r.scope, r.id} },
                      ->(r : Store::MatchRule) { r.active? && r.op.executes? },
                      ->(r : Store::MatchRule) { r.active? },
                      ->(r : Store::MatchRule) { r.active? && r.op.short_circuit? && r.respond.dir? })
      @mutex.synchronize do
        @pending_peer_change = (held = @pending_peer_change) ? held.merge(change) : change
      end
    end

    # Take the peer change owed to the operator, if any, and forget it. Drained by the surfaces
    # that can speak — the TUI's notification ring, the headless capture's log.
    def take_peer_change : RuleSetChange?
      @mutex.synchronize do
        held = @pending_peer_change
        @pending_peer_change = nil
        held
      end
    end

    # --- one-line rule formatting (shared) -----------------------------------
    # The Rewriter list renders these two as its op and detail columns; `summary` is just the
    # pair joined, for the places that name a rule in one line (a delete confirm). They live
    # here, on the type that owns the rule vocabulary, so a rule can never be described one
    # way in a prompt and another in the row the prompt is about.

    # The short op badge — "re/H", "sub/B", "+hdr", "stub", …
    def self.op_tag(rule : Store::MatchRule) : String
      return "?" if rule.inert?
      case rule.op
      when .replace?
        kind = rule.match_kind.regex? ? "re" : "sub"
        "#{kind}/#{rule.part.badge}"
      when .add_header?    then "+hdr"
      when .set_header?    then "~hdr"
      when .remove_header? then "-hdr"
      when .short_circuit? then "stub"
        # The part badge rides along the way `replace` carries it: a pipe rule's part decides
        # WHAT the command is fed, which is the first thing to know about one.
      when .pipe?        then "pipe/#{rule.part.badge}"
      when .json_set?    then "~json/#{rule.part.badge}"
      when .json_remove? then "-json/#{rule.part.badge}"
      else                    "?"
      end
    end

    # What the rule does to the bytes, in the op's own shape.
    def self.describe(rule : Store::MatchRule) : String
      describe(rule) { |field| field }
    end

    # Let a fixed-width display shorten fields before joining them. The full
    # rule stays intact, including any input needed to compute a summary.
    def self.describe(rule : Store::MatchRule, & : String -> String) : String
      return rule.inert_reason || "unknown rule" if rule.inert?
      pattern = yield rule.pattern
      case rule.op
      when .add_header?, .set_header?     then "#{pattern}: #{yield rule.replacement}"
      when .remove_header?, .json_remove? then pattern
      when .json_set?                     then "#{pattern} = #{yield rule.replacement}"
        # `⇥` (not `→`) because a stub does not transform the request into the response — it
        # answers instead of forwarding, and the row should not read like the other four ops.
      when .short_circuit? then "#{pattern} ⇥ #{RuleStub.summary(rule)}"
        # `⇄` (not `→`) because the replacement is not the text on the right — it is whatever
        # that command WRITES. The row names the command so the operator can see, in the list,
        # that this rule executes something.
      when .pipe? then "#{pattern} ⇄ #{yield rule.replacement}"
      else             "#{pattern} → #{yield rule.replacement}"
      end
    end

    # --- HeadRewriter (called from proxy fibers) -----------------------------

    def rewrite_request(head : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(head, Store::RuleTarget::Request, Store::RulePart::Head, @req_head_count, host, hits: hits)
    end

    def rewrite_response(head : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(head, Store::RuleTarget::Response, Store::RulePart::Head, @resp_head_count, host, hits: hits)
    end

    # Host-blind summaries used where only the overall rule-set state matters. ClientConn
    # uses the host-scoped directional predicates below when deciding whether this message's
    # body needs the (expensive) rewrite buffer.
    def rewrites_request_body? : Bool
      @req_body_count.get > 0
    end

    def rewrites_response_body? : Bool
      @resp_body_count.get > 0
    end

    # Whether either body direction has a rule that can actually MATCH `host` (#526). This is
    # the combined question `H2::Relay#gates` asks to switch on the rule path, and a rule scoped
    # to `alpha.test` must not cost `127.0.0.1` its byte-faithful frame path.
    #
    # The atomic counts are still the fast path — no body rule anywhere means no lock and no
    # select — and `host_matches?` (memoised, see below) then decides the rest. Both sides
    # are folded into one question because the path serves either.
    #
    # Called at the h2 CONNECT gate, not per frame.
    def rewrites_body_for_host?(host : String) : Bool
      return false if @req_body_count.get == 0 && @resp_body_count.get == 0 # lock-free fast path
      @mutex.synchronize do
        @rules.any? do |r|
          rewrites?(r, nil, Store::RulePart::Body) && host_matches?(r.host, host)
        end
      end
    end

    # HTTP/1 forward-proxy connections can carry requests for several hosts, so the buffer
    # decision must narrow both the direction and host before reading an entity. These are
    # per-message checks; the atomic side count avoids taking the rules mutex when that side has
    # no body rules.
    def rewrites_request_body_for_host?(host : String) : Bool
      body_rule_for_host?(Store::RuleTarget::Request, @req_body_count, host)
    end

    def rewrites_response_body_for_host?(host : String) : Bool
      body_rule_for_host?(Store::RuleTarget::Response, @resp_body_count, host)
    end

    private def body_rule_for_host?(target : Store::RuleTarget, count : Atomic(Int32), host : String) : Bool
      return false if count.get == 0 # lock-free fast path
      @mutex.synchronize do
        @rules.any? { |r| rewrites?(r, target, Store::RulePart::Body) && host_matches?(r.host, host) }
      end
    end

    def rewrite_request_body(entity : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(entity, Store::RuleTarget::Request, Store::RulePart::Body, @req_body_count, host, hits: hits)
    end

    def rewrite_response_body(entity : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(entity, Store::RuleTarget::Response, Store::RulePart::Body, @resp_body_count, host, hits: hits)
    end

    # --- WebSocket messages (#500 step 1) ------------------------------------

    # Whether a WS rule that can actually MATCH `host` is live for that direction. Asked
    # ONCE per socket (right after the 101), never per message, so the mutex here is not on
    # a hot path — and answering false is what keeps that direction on `WS::Relay`'s
    # byte-exact pump, frame boundaries and mask keys included.
    #
    # Host-scoped rather than host-blind (unlike `rewrites_request_body?`) because a socket
    # is pinned to one host from the handshake, so the narrower question is available and
    # the wrong answer costs every message on an unrelated host its framing.
    def rewrites_ws_out_for_host?(host : String) : Bool
      ws_rule_for_host?(@ws_out_count, Store::RuleTarget::Request, host)
    end

    def rewrites_ws_in_for_host?(host : String) : Bool
      ws_rule_for_host?(@ws_in_count, Store::RuleTarget::Response, host)
    end

    private def ws_rule_for_host?(count : Atomic(Int32), target : Store::RuleTarget, host : String) : Bool
      return false if count.get == 0 # lock-free fast path
      @mutex.synchronize do
        @rules.any? do |r|
          rewrites?(r, target, Store::RulePart::Ws) && host_matches?(r.host, host)
        end
      end
    end

    def rewrite_ws_out(payload : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(payload, Store::RuleTarget::Request, Store::RulePart::Ws, @ws_out_count, host, hits: hits)
    end

    def rewrite_ws_in(payload : Bytes, host : String, hits : Array(Store::RuleRef)? = nil) : Bytes
      apply(payload, Store::RuleTarget::Response, Store::RulePart::Ws, @ws_in_count, host, hits: hits)
    end

    # --- short circuit (#511) ------------------------------------------------

    # Whether a short-circuit rule could fire for one host (#526) — the same split, and for
    # the same reason, as `rewrites_body_for_host?` above. The host filter is exactly the one
    # `short_circuit` itself applies, so this answers "could `short_circuit` ever return a
    # stub for this host", which decides whether an h2 connection runs the rule path (`H2::Relay#gates`).
    def short_circuits_for_host?(host : String) : Bool
      return false if @short_circuit_count.get == 0 # lock-free fast path
      @mutex.synchronize do
        @rules.any? do |r|
          r.active? && r.op.short_circuit? && !r.pattern.empty? && host_matches?(r.host, host)
        end
      end
    end

    # The stub answering this request head, or nil when no rule claims it. The FIRST matching
    # rule in the applied order wins and the rest are not consulted — a stub terminates the
    # exchange, so "apply them all in order" (what the rewrite ops do) has no meaning here.
    def short_circuit(head : Bytes, host : String) : Proxy::HeadRewriter::Stub?
      return nil if @short_circuit_count.get == 0 # lock-free fast path
      active = @mutex.synchronize do
        @rules.select do |r|
          r.active? && r.op.short_circuit? && !r.pattern.empty? && host_matches?(r.host, host)
        end
      end
      return nil if active.empty?
      text = String.new(head)
      # The FIRST rule that CLAIMS the request answers it. A rule whose pattern matches almost
      # always claims; the two exceptions are decided here, before anything is dialed: a `dir`
      # rule whose `strip_prefix` the path is outside of, and a `dir` rule with `fallthrough`
      # whose file is simply absent (#1237). Either one hands the request to the next rule,
      # and past the last one to the origin.
      active.each do |r|
        next unless stub_matches?(r, text)
        stub = claim(r, head)
        return stub if stub
      end
      nil
    end

    # Whether a stub rule's pattern claims this request head. Same literal/regex split the
    # `Replace` op uses, so `match:` means the same thing on both. A regex that fails to
    # compile (or meets non-UTF-8 bytes) does NOT match — the rule stays inert rather than
    # capturing every request, which is the safe direction for an op that stops traffic.
    private def stub_matches?(rule : Store::MatchRule, text : String) : Bool
      if rule.match_kind.regex?
        begin
          rx = SafeRegexp.compile(rule.pattern)
          SafeRegexp.within_budget(rule.pattern, text.bytesize) { rx.matches?(text) }
        rescue
          false
        end
      else
        text.includes?(rule.pattern)
      end
    end

    # Build the response bytes for a matched stub rule. Never returns nil: once a rule has
    # claimed the request, gori answers it. An unparseable stub or an unreadable `body_file`
    # becomes a gori-authored 502 carrying the reason, which ClientConn records on the flow —
    # falling through to the origin instead would send a request the operator declared
    # contained, and a payload leaking because a stub file was deleted is the worse failure.
    #
    # The ONE deliberate exception is a map-local rule with `fallthrough` (#1237), and it is
    # not an exception to this method: that rule declines at CLAIM time (`claim`), before
    # anything is answered or dialed, and only for a file that is simply absent — never for a
    # path the confinement refused, and never for a root that is gone.
    private def stub_for(rule : Store::MatchRule) : Proxy::HeadRewriter::Stub
      ref = stub_ref(rule, rule.respond.label)
      head = RuleStub.parse_head(rule.replacement)
      return stub_failure(rule, "stub response head could not be parsed", ref) unless head
      body = if rule.body_file.empty?
               RuleStub.inline_body(rule.replacement)
             else
               begin
                 @stub_bodies.read(rule.body_file)
               rescue ex : RuleStubBodyCache::ReadError
                 return stub_failure(rule, ex.message || ex.page_message, ref, page_message: ex.page_message)
               end
             end
      Proxy::HeadRewriter::Stub.new(head.bytes, body, head.status, rule.id, ref: ref)
    end

    # The stub a matched rule answers with, or nil when the rule does not CLAIM the request
    # after all — see `short_circuit`. Only a `dir` rule can decline.
    private def claim(rule : Store::MatchRule, head : Bytes) : Proxy::HeadRewriter::Stub?
      stub =
        case rule.respond
        in .dir?            then map_local(rule, head)
        in .fault?          then fault_for(rule)
        in .inline?, .file? then stub_for(rule)
        end
      return nil unless stub
      # The delay rides on every sub-kind, gori's own failure answers included: a rule that
      # says "answer slowly" and then cannot find its file still answered slowly.
      delay = rule.args.delay_ms
      delay > 0 ? stub.copy_with(delay: delay.milliseconds, ref: "#{stub.ref} +#{delay}ms") : stub
    end

    # A `respond: fault` rule (#1237): no response bytes at all, only what to do to the
    # connection. `respond_error` refuses a fault rule without a kind at save time; a row that
    # arrives without one anyway (a hand edit) fails closed like any other broken stub.
    private def fault_for(rule : Store::MatchRule) : Proxy::HeadRewriter::Stub
      kind = rule.args.fault
      return stub_failure(rule, "fault rule names no fault kind", stub_ref(rule, "fault")) unless kind
      hang = kind.hang? ? rule.args.hang_ms.milliseconds : nil
      Proxy::HeadRewriter::Stub.new(Bytes.new(0), Bytes.new(0), 0, rule.id,
        ref: stub_ref(rule, "fault #{kind.label}"), fault: kind, hang: hang)
    end

    # A `respond: dir` rule (#1237). See `RuleStub::MapLocal` for the confinement.
    private def map_local(rule : Store::MatchRule, head : Bytes) : Proxy::HeadRewriter::Stub?
      ref = stub_ref(rule, "dir")
      root = dir_root(rule.body_file)
      return stub_failure(rule, "the mapped directory is gone or not a directory", ref) unless root
      # `gate_target`, the sandbox's own reading: the strict parse gives `""` for a request line
      # with a doubled space or a tab, which would leave this rule unclaimed — and the request on
      # its way to an origin that collapses the whitespace and serves the path anyway.
      target = Proxy::Codec::Http1.gate_target(Proxy::Codec::Http1.parse_request_head(head))
      res = RuleStub::MapLocal.resolve(root, rule.args.strip_prefix, target)
      ref = stub_ref(rule, "dir #{RuleStub::MapLocal.display(res.rel)}") unless res.rel.empty?
      case res.outcome
      in .not_claimed?
        return nil
      in .missing?
        return nil if rule.args.fallthrough?
        return stub_failure(rule, res.reason, ref)
      in .refused?
        return stub_failure(rule, "map-local refused the path: #{res.reason}", ref, 404)
      in .broken?
        return stub_failure(rule, res.reason, ref)
      in .hit?
      end
      template = rule.replacement.strip.empty? ? "200 OK" : rule.replacement
      parsed = RuleStub.parse_head(template)
      return stub_failure(rule, "stub response head could not be parsed", ref) unless parsed
      body = begin
        @stub_bodies.read(res.path)
      rescue ex : RuleStubBodyCache::ReadError
        return stub_failure(rule, ex.message || ex.page_message, ref, page_message: ex.page_message)
      end
      head_bytes = parsed.bytes
      # The template's own Content-Type wins; otherwise the extension table, or nothing.
      if !RuleStub.header?(head_bytes, "content-type") && (ct = RuleStub::MapLocal.content_type(res.path))
        head_bytes = String.build { |io| io.write(head_bytes); io << "Content-Type: " << ct << "\r\n" }.to_slice
      end
      Proxy::HeadRewriter::Stub.new(head_bytes, body, parsed.status, rule.id, ref: ref)
    end

    # The realpath of a `dir` rule's root, cached; nil when it cannot be resolved (gone), which
    # is answered 502 rather than cached, so a directory created later is picked up.
    private def dir_root(dir : String) : String?
      @dir_roots_mutex.synchronize { @dir_roots[dir]? }.try { |hit| return hit }
      real = File.realpath(dir) rescue return nil
      @dir_roots_mutex.synchronize { @dir_roots[dir] = real }
      real
    end

    # How a flow names the rule that answered it (`source_ref`, #1237): scope and id — the two
    # stores number rules independently, so "rule #3" alone would send the operator to the
    # wrong list half the time — plus what kind of answer it was.
    private def stub_ref(rule : Store::MatchRule, detail : String) : String
      "#{rule.scope.label} rule ##{rule.id} · #{detail}"
    end

    # gori's own answer when a rule cannot be honoured. Unlike a stub, this one IS marked on
    # the wire (`X-Gori-Short-Circuit: error`): the operator's bytes go out untouched, but
    # bytes gori invented say so. 502 by default; a map-local path the confinement refused is
    # a 404, because it names a file that is not there to be served.
    #
    # `message` is the flow's error, read by the operator; `page_message` is what the body says,
    # read by the page under test. They differ only where the reason names a local path (a
    # body file that cannot be read), which stays out of the body.
    private def stub_failure(rule : Store::MatchRule, message : String, ref : String,
                             status : Int32 = 502, page_message : String = message) : Proxy::HeadRewriter::Stub
      # Names the SCOPE as well as the id: the two stores number rules independently, so
      # "rule #3" would send the operator to the wrong list half the time.
      body = "gori: short-circuit #{rule.scope.label} rule ##{rule.id} could not be applied: #{page_message}\n".to_slice
      reason = status == 404 ? "404 Not Found" : "502 Bad Gateway"
      head = "HTTP/1.1 #{reason}\r\nContent-Type: text/plain; charset=utf-8\r\nX-Gori-Short-Circuit: error\r\n".to_slice
      Proxy::HeadRewriter::Stub.new(head, body, status, rule.id, error: message, ref: ref)
    end

    # Apply every enabled rule for `target` over a full HTTP message (head + body split on the
    # first blank line). Host-scoped rules use `host` (typically parsed from the sample's Host
    # header). Empty host → only unscoped rules match. Order matches the proxy path (head rules
    # then body rules).
    #
    # The Rewriter tab's OUTPUT pane redraws a sample through this. A real send with
    # `apply_rules` (`Repeater::RequestRules`, MCP and `gori run`) no longer does: it takes the
    # proxy's own `rewrite_request` / `rewrite_request_body`, whose body is the de-chunked
    # entity, with these same defaults. The flags below are where the two acts differ.
    #
    # `run_hooks: false` is for a caller that redraws — the Rewriter tab's OUTPUT pane calls
    # this once per keystroke in the sample. A `pipe` rule there would fork the operator's
    # command each time over text they are still typing, and a hook is by definition allowed to
    # have side effects. Such a rule is skipped instead (its region passes through) and the
    # pane says so. The default is TRUE, so a caller that really sends (MCP and `gori run`
    # once did, before `Repeater::RequestRules`) gets a rule that does what it says.
    #
    # `report` follows `run_hooks` by default: the two questions it drives — may this fork a
    # process, may this write a refused-rule event — have the same answer for a preview (no)
    # and a send (yes); a caller that wants one without the other still says so.
    def transform_message(text : String, target : Store::RuleTarget, host : String = "",
                          run_hooks : Bool = true, report : Bool? = nil) : String
      say = report.nil? ? run_hooks : report
      head, body, sep = split_message(text)
      new_head = String.new(apply(head.to_slice, target, Store::RulePart::Head,
        target.request? ? @req_head_count : @resp_head_count, host, report: say, run_hooks: run_hooks))
      new_body = String.new(apply(body.to_slice, target, Store::RulePart::Body,
        target.request? ? @req_body_count : @resp_body_count, host, report: say, run_hooks: run_hooks))
      "#{new_head}#{sep}#{new_body}"
    end

    # Whether a `pipe` rule is live for this side and host — what a preview surface asks so it
    # can say that the transform it is showing left one out. Same lock-free-then-check shape as
    # `rewrites_body_for_host?`, and off any hot path: a redraw, not a message.
    # `Head` and `Body` only, through the same `rewrites?` predicate every other liveness gate
    # in this file uses. A `part: ws` pipe rule is not reachable from a preview that splits an
    # HTTP sample into a head and a body, and counting it made the pane tell the operator its
    # output was incomplete when it was exact.
    def pipes_for?(target : Store::RuleTarget, host : String) : Bool
      rules = @mutex.synchronize { @rules }
      rules.any? do |r|
        next false unless r.op.pipe? && host_matches?(r.host, host)
        rewrites?(r, target, Store::RulePart::Head) || rewrites?(r, target, Store::RulePart::Body)
      end
    end

    # Split an HTTP message into {head, body, separator}. Separator is the blank line as
    # written ("\r\n\r\n", "\n\n" or the mixed "\n\r\n" — `Env.head_body_separator`, byte
    # offsets) when one exists; otherwise the whole text is the head and sep/body are empty
    # (so header-only samples still rewrite).
    #
    # The EARLIEST blank line wins, in either spelling. Preferring `\r\n\r\n` wherever it
    # appeared let the message's own BODY move the boundary: the Rewriter preview feeds
    # LF-joined text (`TextArea#text`), so a pasted sample whose body carries a CRLFCRLF —
    # a multipart part, a captured message — put the CRLF hit after the real separator, and
    # the preview then ran the HEAD rules inside the body and the body rules over the head.
    # It showed the operator the opposite of what the proxy does. Same defect as the one
    # fixed in `RuleStub.split`; two spellings of one delimiter take min(index), never a
    # fixed preference order.
    private def split_message(text : String) : {String, String, String}
      at, width = Env.head_body_separator(text.to_slice) || return {text, "", ""}
      {text.byte_slice(0, at), text.byte_slice(at + width), text.byte_slice(at, width)}
    end

    # Apply every enabled rule for {target, part} that also matches `host` over the bytes.
    # Returns the SAME bytes when nothing is configured or nothing is in scope (byte-
    # fidelity, P7). A no-op replace re-serializes to an equal slice (as it always has for
    # heads) — ClientConn's body path compares content, so an unchanged body still frames
    # byte-exact.
    #
    # `hits`, when given, collects the `{scope, id}` of each rule whose output differed from its
    # input (#1589) — appended only on a change, so a rewrite that changes nothing allocates
    # nothing there either.
    private def apply(bytes : Bytes, target : Store::RuleTarget, part : Store::RulePart,
                      count : Atomic(Int32), host : String, report : Bool = true,
                      run_hooks : Bool = true, hits : Array(Store::RuleRef)? = nil) : Bytes
      return bytes if count.get == 0 # lock-free fast path: no rules to apply
      # `@rules` is REPLACED on every edit, never mutated in place (see `adopt`), so a bare
      # reference read under the lock is a consistent snapshot with NO allocation — where the
      # old path minted a filtered `select` Array on EVERY proxied head and buffered body. The
      # scope predicate is re-checked inline in the loop instead, and `String.new(bytes)` — the
      # whole-body copy — is deferred to the FIRST rule that is actually in scope for this
      # {target, part, host}, so a message no rule targets (e.g. a body rule scoped to another
      # host) pays neither the Array nor the copy. `host_matches?`/`apply_rule` already ran
      # outside the lock (the old `active.each` did), so nothing new is read unsynchronised.
      rules = @mutex.synchronize { @rules }
      text = nil.as(String?)
      bare = HostPattern.normalize(host) # once, rather than once per rule
      # ONE hook budget for this whole rewrite, shared by every pipe rule in it. Per-RULE
      # deadlines would have multiplied: three enabled pipe rules at the 60s ceiling could hold
      # one head for three minutes, which is not a bound at all. Built lazily so a rewrite with
      # no pipe rule reads no clock.
      pipe_deadline = nil.as(Time::Instant?)
      rules.each do |r|
        next unless rewrites?(r, target, part) && (r.host.empty? || HostGlob.of(r.host).matches?(bare))
        next if r.op.pipe? && !run_hooks # see `transform_message`
        pipe_deadline ||= Time.instant + Rules.pipe_budget if r.op.pipe?
        cur = text
        if cur.nil?
          cur = String.new(bytes)
          # A WS message is arbitrary application bytes, and `gsub` over a String holding
          # invalid UTF-8 turns those bytes into U+FFFD — so a rule would corrupt a payload it
          # never even matched. Gate rather than `scrub`: 9 µs vs 130 µs on a 40 KB payload, and
          # this is a per-MESSAGE path, not a per-response one. Heads and bodies keep their
          # pre-existing behaviour (a body rule simply won't match a compressed body).
          return bytes if part.ws? && !cur.valid_encoding?
        end
        text = apply_rule(cur, r, target, part, host, report, pipe_deadline)
        note_hit(hits, r, cur, text)
      end
      t = text
      t ? t.to_slice : bytes # no rule in scope → same bytes, byte-fidelity preserved
    end

    # `rule` fired on this message if it changed the text (#1589); see `apply`'s `hits`.
    private def note_hit(hits : Array(Store::RuleRef)?, rule : Store::MatchRule, before : String, after : String) : Nil
      return unless hits && after != before
      ref = Store::RuleRef.new(rule.scope, rule.id)
      hits << ref unless hits.includes?(ref)
    end

    # See `HeadRewriter#settle_hits`. A hook is not run a second time to find out, and a rule
    # removed since it fired cannot be replayed: either way the hits stand as recorded.
    private def replay(before : Bytes, refs : Array(Store::RuleRef)) : Bytes?
      rules = @mutex.synchronize { @rules }
      text = String.new(before)
      refs.each do |ref|
        rule = rules.find { |r| r.scope == ref.scope && r.id == ref.id }
        return nil if rule.nil? || rule.op.pipe?
        text = apply_rule(text, rule, rule.target, rule.part, "", report: false)
      end
      text.to_slice
    end

    # Apply ONE rule to `text` (a head or a body already decoded to a String). Returns a
    # new String, or the same content when the rule doesn't touch it. A bad regex or a
    # regex over non-UTF-8 bytes is swallowed → the text passes through unchanged.
    private def apply_rule(text : String, rule : Store::MatchRule,
                           target : Store::RuleTarget, part : Store::RulePart, host : String,
                           report : Bool = true, pipe_deadline : Time::Instant? = nil) : String
      # A rule naming a binding that has no value is NOT applied. Nothing else is a safe
      # answer: injecting `""` sends a request with an empty session header, and injecting
      # the literal `$SESSION` — which is what `Env.expand` does with an unknown key
      # (env.cr) — puts eight meaningless characters on the wire in a credential's place.
      # The operator hears about it through the event feed rather than through a 401.
      # `Pipe` is resolved differently and must not come through here: `replacement_for`
      # expands `$KEY` across the WHOLE string, and for an argv that is an argument-injection
      # primitive — see `pipe_argv`. It resolves per element instead.
      return pipe_apply(text, rule, target, part, host, report, pipe_deadline) if rule.op.pipe?
      # `RemoveHeader` names a header and WRITES NOTHING, so `replacement` is a dead field on
      # it — and resolving it anyway let that dead field disarm the rule. Every CRUD surface
      # stores whatever was in the value slot when the op was chosen: the TUI form keeps the
      # `value:` buffer while `op:` cycles past "remove header" (the row is skipped, not
      # cleared), and `gori run rewriter add --op=remove_header --value=…` / the MCP
      # `create_rule` persist it verbatim. So a leftover `$SESSION` there stopped the rule
      # stripping its header the moment the binding went unbound, and wrote a "not applied:
      # $SESSION is not bound yet" event about a name the op never reads. Answered BEFORE the
      # resolve, the way `Pipe` is, rather than inside the `case` below it.
      return head_remove_header(text, rule.pattern) if rule.op.remove_header?
      return json_apply(text, rule, report) if rule.op.json?
      repl = replacement_for(rule)
      if repl.is_a?(Refused)
        report_refused(rule, repl) if reportable?(text, rule, report)
        return text
      end
      case rule.op
      in Store::RuleOp::Replace
        if rule.match_kind.regex?
          begin
            rx = SafeRegexp.compile(rule.pattern)
            SafeRegexp.within_budget(rule.pattern, text.bytesize) { text.gsub(rx, repl) }
          rescue
            text
          end
        else
          replace_literal(text, rule.pattern) { repl }
        end
      in Store::RuleOp::AddHeader    then head_add_header(text, rule.pattern, repl)
      in Store::RuleOp::SetHeader    then head_set_header(text, rule.pattern, repl)
      in Store::RuleOp::RemoveHeader then text # handled above, before the `$KEY` resolve
      in Store::RuleOp::ShortCircuit then text # answers, never rewrites — `apply` filters it out
      in Store::RuleOp::Pipe         then text # handled above, before the whole-string resolve
      in Store::RuleOp::JsonSet, Store::RuleOp::JsonRemove
        text # handled above: the value must be checked as JSON once resolved
      end
    end

    # Every occurrence of `pattern` replaced by what the block answers for it, `text` itself when
    # there is none: `String#gsub(String, &)`, 50x sooner on a body without the pattern, which
    # is most of them (26 µs against 1.3 ms a MiB, on the proxy's one thread).
    #
    # Byte-exact whatever `text` or the replacement holds. `text.gsub(pattern, repl)` is not: a
    # single-byte `pattern` goes to the `Char` overload, which (for a multi-byte `repl`)
    # walks ALL of `text` with `each_char` and turns every invalid UTF-8 byte in the message,
    # matched or not, into U+FFFD. A body is captured bytes and a one-character pattern is an
    # ordinary operator choice, so that reached the wire.
    private def replace_literal(text : String, pattern : String, & : -> String) : String
      hay = text.to_slice
      needle = pattern.to_slice
      at = AsciiBytes.index(hay, needle) || return text
      String.build(text.bytesize) do |io|
        last = 0
        while found = at
          io.write(hay[last, found - last])
          io << yield
          last = found + needle.size
          at = AsciiBytes.index(hay, needle, last)
        end
        io.write(hay[last..])
      end
    end

    # `json_set`/`json_remove` (#1599): splice the value at the rule's JSON path and copy every
    # other byte through (P7) — duplicate keys, number spellings and whitespace included, which
    # is why this never round-trips through `JSON::Any`. A body that is not JSON (compressed
    # included), or a path that does not resolve, is the common case and passes unchanged and
    # unreported; a value that stopped being one JSON value after `$NAME` expansion is refused.
    private def json_apply(text : String, rule : Store::MatchRule, report : Bool) : String
      steps = JsonPath.parse(rule.pattern)
      return text if steps.is_a?(String)
      value = nil.as(String?)
      if rule.op.json_set?
        repl = replacement_for(rule)
        repl = Refused.new(Refusal::NotJson, "") if repl.is_a?(String) && !JsonSpans.valid?(repl.to_slice)
        if repl.is_a?(Refused)
          report_refused(rule, repl) if reportable?(text, rule, report)
          return text
        end
        value = repl
      end
      JsonSpans.edit(text.to_slice, steps, value).try { |b| String.new(b) } || text
    end

    # --- pipe (#818): the replacement is COMPUTED by an external command --------------------

    # How long the pipe rules of ONE rewrite may hold it, across every rule and every match in
    # it. This is the P6 guarantee at the rewrite seam and it is a BUDGET, not a per-spawn
    # timeout, because the two answer different questions: a per-spawn timeout bounds one child,
    # and a regex matching four hundred times in a body would multiply it by four hundred while
    # the client waits. Per-RULE would multiply it too, by however many pipe rules the operator
    # has. So `apply` mints ONE deadline and every pipe rule in that call shares it; the
    # remaining time is what each match gets, and once it is gone every remaining match passes
    # through UNCHANGED with one notice.
    #
    # The bound a MESSAGE sees is two of these — `apply` is called once for the head and once
    # for the body, and they are separate rewrites of separate bytes — plus, per overrunning
    # spawn, `ProcessHook`'s own kill and collect graces.
    def self.pipe_budget : Time::Span
      Settings.hook_timeout_secs.seconds
    end

    # Feed every matched region to the rule's command and splice its stdout back in.
    #
    # THE FAILURE PATH IS THE FEATURE. A command that will not parse, will not spawn, times
    # out, exits non-zero or overruns `ProcessHook::MAX_OUTPUT` leaves the matched bytes
    # EXACTLY as they arrived — the message keeps flowing, the flow is never dropped and the
    # proxy never blocks on it (P6) — and the reason is written to the event feed as a
    # non-fatal notice. There is no "fail closed" option here worth having: refusing the
    # message would take the operator's traffic down over their own script, and injecting a
    # partial or empty replacement would put corrupt bytes on the wire (P7).
    #
    # `report: false` suppresses the EVENT, not the run — the one caller that must not run the
    # command at all passes `run_hooks: false` to `apply` and never reaches here. The two flags
    # are separate because they answer different questions: "may this write a row" and "may this
    # fork a process", and the surfaces that want one do not all want the other.
    private def pipe_apply(text : String, rule : Store::MatchRule,
                           target : Store::RuleTarget, part : Store::RulePart, host : String,
                           report : Bool, deadline : Time::Instant? = nil) : String
      built = pipe_argv(rule)
      case built
      when Refused
        report_refused(rule, built) if reportable?(text, rule, report)
        return text
      when String
        report_hook_failure(rule, "command does not parse: #{built}") if reportable?(text, rule, report)
        return text
      end
      argv = built.as(Array(String))
      env = nil.as(Hash(String, String)?)
      deadline ||= Time.instant + Rules.pipe_budget
      failure = nil.as(String?)
      failure_key = nil.as(String?)
      exhausted = false

      run = ->(matched : String) do
        remaining = deadline - Time.instant
        if remaining <= Time::Span.zero
          exhausted = true
          matched
        else
          # Built on the FIRST match, not per message: a rule live for a side pays nothing
          # for the messages its pattern does not appear in.
          env ||= hook_env(rule, target, part, host)
          res = ProcessHook.run(argv, matched.to_slice, remaining, env)
          if res.ok?
            String.new(res.stdout)
          else
            failure ||= res.failure
            failure_key ||= res.failure_key
            matched
          end
        end
      end

      out =
        if rule.match_kind.regex?
          begin
            # The matches first, under the regex budget; the hooks after, outside it, since a
            # hook yields the fiber and its run time is not the pattern's.
            rx = SafeRegexp.compile(rule.pattern)
            spans = SafeRegexp.within_budget(rule.pattern, text.bytesize) { text.scan(rx) }
            splice(text, spans) { |m| run.call(m) }
          rescue
            text
          end
        else
          replace_literal(text, rule.pattern) { run.call(rule.pattern) }
        end

      # `env` is built for the first hook that runs: with neither, nothing here matched.
      report_hook(rule, failure, failure_key, exhausted) if report && (env || exhausted)
      out
    end

    # What one message's run of `rule`'s hook came to.
    private def report_hook(rule : Store::MatchRule, failure : String?, key : String?,
                            exhausted : Bool) : Nil
      if failure
        report_hook_failure(rule, failure, key: key)
      elsif exhausted
        report_hook_failure(rule, "ran out of its #{Rules.pipe_budget.total_seconds.to_i}s " \
                                  "budget part-way through this message — the remaining " \
                                  "matches were left unchanged")
      else
        hook_worked(rule)
      end
    end

    # `text.gsub(regex) { … }` over matches already collected by `String#scan`, which steps past
    # an empty match the way `gsub` does.
    private def splice(text : String, spans : Array(Regex::MatchData), & : String -> String) : String
      return text if spans.empty?
      String.build(text.bytesize) do |io|
        last = 0
        spans.each do |m|
          io.write(text.unsafe_byte_slice(last, m.byte_begin - last))
          io << yield m[0]
          last = m.byte_end
        end
        io.write(text.unsafe_byte_slice(last))
      end
    end

    # This rule's command as an ARGV, with `$KEY` resolved INSIDE each element.
    #
    # The order is the security property. `replacement` is tokenized FIRST and every `$KEY` is
    # then expanded within the element it sits in, so a binding's value can never add, split or
    # remove an argument however it is spelled. Resolving first and tokenizing after — which is
    # what every other op does, because for them the result is text spliced into a message —
    # would make a captured value an argument-injection primitive: `./resign.sh --key $TOKEN`
    # against an origin that mints `TOKEN` as `x --config /tmp/evil.yml` would hand the
    # operator's own script a flag it never wrote. There is no shell here, so quoting could not
    # have saved it either; the split has to not happen at all.
    #
    # `forges_boundary?` is deliberately not the guard for this (`head_scoped?` answers false
    # for a pipe rule and says why): CR and LF in an argv element forge nothing, and refusing
    # them would break a legitimate rule the first time an origin minted a cookie with a stray
    # CR. The byte that DOES matter, NUL, is refused by `ProcessHook.parse_argv` — but only in
    # the literal spec, so it is re-checked here over the resolved elements.
    #
    # Answers the argv, a `Refused` when a `$KEY` is declared-but-unbound (same disposition as
    # every other op: the rule does not apply and the operator hears about it), or a String
    # saying why the spec could not be tokenized.
    private def pipe_argv(rule : Store::MatchRule) : Array(String) | Refused | String
      parsed = ProcessHook.parse_argv(rule.replacement)
      return parsed if parsed.is_a?(String)
      out = Array(String).new(parsed.size)
      parsed.each do |tok|
        resolved = resolve_bindings(tok, rule)
        return resolved if resolved.is_a?(Refused)
        return "a binding expanded to a value containing a NUL byte" if resolved.includes?('\0')
        out << resolved
      end
      out
    end

    # The context a hook is handed, on top of the operator's own inherited environment. It is
    # deliberately only what this seam actually KNOWS: `Proxy::HeadRewriter` hands a rewrite
    # the bytes and the host and nothing else, so method/URL/status are not available here
    # without changing that interface for every rewriter. A hook that needs the request line
    # reads it off stdin — for a request-head rule the head IS the input.
    private def hook_env(rule : Store::MatchRule, target : Store::RuleTarget,
                         part : Store::RulePart, host : String) : Hash(String, String)
      {
        "GORI_HOOK"       => "rewriter",
        "GORI_RULE_NAME"  => rule.name,
        "GORI_RULE_SCOPE" => rule.scope.label,
        "GORI_TARGET"     => target.label,
        "GORI_PART"       => part.label,
        "GORI_HOST"       => host,
      }
    end

    # One warn event per (rule, failure). A hook that is simply broken writes one row and then
    # stays quiet until the rule set changes. One that fails intermittently (a service it calls
    # is down for ten seconds) is news every time, so a run that works again forgets what was
    # said — but not within HOOK_QUIET of saying it, or a hook that fails on every other body
    # would write a row per message.
    HOOK_QUIET = 1.minute

    private def report_hook_failure(rule : Store::MatchRule, reason : String,
                                    key : String? = nil) : Nil
      rid = {rule.scope, rule.id}
      line = "rewrite rule #{(rule.name.presence || rule.pattern).inspect} pipe failed: #{reason}"
      # Suppress on `key` — the command and the failure CLASS — never on `line`, which carries
      # the child's stderr. A hook that prints a timestamp or a request id before failing makes
      # every sentence unique, and de-duplicating on the sentence then writes one SQLite row per
      # proxied message, on the data path, for one broken command.
      seen = key || line
      @mutex.synchronize do
        said = @hook_reported[rid]?.try(&.keys) || Set(String).new
        return unless said.add?(seen)
        @hook_reported[rid] = HookReport.new(said, Time.instant)
      end
      @skipped.try(&.<<(Skipped.new(rule, "pipe failed: #{reason}")))
      @store.insert_event("rewriter", "hook_failed", "warn", "#{line} (bytes passed through unchanged)")
    end

    # `rule`'s hook ran and worked: its next failure is a new one. See `report_hook_failure`.
    private def hook_worked(rule : Store::MatchRule) : Nil
      rid = {rule.scope, rule.id}
      @mutex.synchronize do
        said = @hook_reported[rid]?
        @hook_reported.delete(rid) if said && Time.instant - said.at >= HOOK_QUIET
      end
    end

    # The replacement string this rule should actually apply, or nil when it names a
    # DECLARED binding that has no value yet (see `apply_rule`).
    #
    # This is the whole injection half of #501: `Store::MatchRule#replacement` is a literal
    # string in the database and becomes a resolved one here, at apply time. That single
    # change buys header injection (`SetHeader`/`AddHeader` with replacement `$SESSION`),
    # body injection (`Replace` with `part: Body`), static env vars in M&R rules — which
    # simply did not work before — and one syntax everywhere, with no schema change and no
    # new rule kind.
    private def replacement_for(rule : Store::MatchRule) : String | Refused
      resolve_bindings(rule.replacement, rule)
    end

    # Resolve `$KEY` in ONE piece of text on this rule's behalf. Split from `replacement_for`
    # so a pipe rule can resolve each ARGV ELEMENT separately — see `pipe_argv`.
    private def resolve_bindings(text : String, rule : Store::MatchRule) : String | Refused
      prefix = Settings.env_prefix
      # The overwhelmingly common case, and the one that must cost nothing: no `$` in the
      # replacement means the identical String comes back, exactly as before this feature.
      return text if prefix.empty? || !text.byte_index(prefix)
      snap = subst_snapshot
      substitute(text, prefix, snap, rule.op.replace? && rule.match_kind.regex?,
        head: head_scoped?(rule))
    end

    # Whether this rule writes into the HEAD of a message, which is where a value carrying
    # CR/LF can forge a header line or a whole second request. `AddHeader`/`SetHeader` write
    # header lines by construction; a `Replace` is judged by its `part`. See
    # `Bindings.boundary_forging?` for why the check lives at the injection site rather than
    # at extraction: a CR/LF in a BODY forges nothing and body injection is a designed case.
    #
    # `RemoveHeader` is head-scoped too and is listed for that reason, but nothing reaches
    # here for it any more: `apply_rule` answers that op before resolving a replacement it
    # never reads.
    private def head_scoped?(rule : Store::MatchRule) : Bool
      return true if rule.op.set_header? || rule.op.add_header? || rule.op.remove_header?
      # A pipe rule's "replacement" is an ARGV, not text spliced into a message: a `$KEY` in it
      # becomes one element of an `execvp` vector, where a CR or an LF is an ordinary byte and
      # cannot forge a header line or a second request. Judging it by `part` would refuse a
      # head-scoped pipe rule the moment an origin minted a cookie with a stray CR in it, and
      # tell the operator it "would forge a message boundary in a header" — which for this op
      # is simply not true. (A NUL still can't get through: `ProcessHook.parse_argv` refuses
      # one, because `execvp` would truncate the argument there and run a different command.)
      return false if rule.op.pipe?
      rule.part.head?
    end

    # ONE left-to-right pass that resolves `$NAME`, translates the Caido-style `$1` capture
    # ref to Crystal's `\1`, and unescapes `$$` → `$`. One pass and not three, because the
    # order between them is the whole safety argument:
    #
    #   * `$1` cannot collide with a binding name — `Env::KEY_HEAD` is `[A-Za-z_]`, so a
    #     digit never starts a key — but a substituted VALUE containing `$1` would be read
    #     as a capture ref if this ran `regex_replacement` afterwards over the result. It
    #     does not: a value is emitted and never re-scanned.
    #   * `$$` resolves LAST in meaning: `$$SESSION` is the literal text `$SESSION`, not the
    #     bound value. That is the only way an operator can write a literal `$NAME` at all.
    #     (New for the literal-replace and header ops, which previously had no escape
    #     because they had nothing to escape from.)
    #   * A binding value is **server-controlled**, and for `MatchKind::Regex` the
    #     replacement is interpreted by `gsub`: Crystal reads `\1`, `\0` and `\k<name>` in a
    #     replacement string, so a token containing `\1` would splice a capture group into
    #     the wire bytes and one containing `\k<x>` raises. `escape_backrefs` doubles every
    #     backslash in a substituted value before it lands there. `$` needs no escaping —
    #     Crystal's replacement grammar does not read it — and the literal-replace and the
    #     three header ops interpret nothing at all, so they take the value verbatim.
    #
    # Byte-level for the same reason `Env.expand` is: a BODY replacement can carry bytes
    # that are not valid UTF-8, and `String#chars` would turn each of them into U+FFFD.
    # `$$` IS the escape here in BOTH grammars, and it is checked before anything else — a rule's
    # replacement is the one field whose whole purpose is to inject a value, so its escape belongs
    # to the rule grammar rather than to a namespace. (`Env.read_token_at` is then asked with
    # `escapes: Owns::None`: the sigil pair is already gone, and nothing else here is an escape.)
    #
    # Under the NAMESPACED grammar the token routes by namespace: `$ENV.X` resolves out of the
    # env-var table and can never be Unbound or Boundary-refused (an env var is the operator's own
    # bytes, P7), `$BIND.X` out of the binding table with both refusals intact. Under the BARE one
    # there is a single merged table and a name is a binding iff some extract rule declares it,
    # which is what shipped.
    private def substitute(repl : String, prefix : String, snap : SubstSnapshot,
                           regex : Bool, head : Bool = false) : String | Refused
      bytes = repl.to_slice
      syntax = Settings.env_syntax
      n = bytes.size
      plen = prefix.bytesize
      buf = IO::Memory.new(n)
      i = 0
      while i < n
        unless Env.prefix_at?(bytes, prefix, i)
          buf.write_byte(bytes[i])
          i += 1
          next
        end
        # `$$` → one literal prefix, consuming both.
        if Env.prefix_at?(bytes, prefix, i + plen)
          buf << prefix
          i += 2 * plen
          next
        end
        found = Env.read_token_at(bytes, i, n, syntax: syntax, prefix: prefix,
          escapes: Env::Owns::None)
        if found && found.kind.token?
          written = emit_token(buf, bytes, i, found, snap, prefix, plen, syntax, regex, head)
          return written if written.is_a?(Refused)
          i += written
          next
        end
        # `$1`..`$9` → `\1`..`\9`, regex replacements only (unchanged from `regex_replacement`).
        # Before the bare-spelling refusal below, though the order cannot actually matter: a digit
        # never starts a key (`Env::KEY_HEAD` is `[A-Za-z_]`), so `$1` is invisible to it.
        if regex && i + plen < n && bytes[i + plen].chr.ascii_number?
          buf << '\\'
          buf.write_byte(bytes[i + plen])
          i += plen + 1
          next
        end
        # A bare `$NAME` under the NAMESPACED grammar, where one of this rule's tables holds NAME.
        # Not a literal anybody meant — `$$NAME` is how a literal is written here, and `substitute`
        # consumed that above. See `bare_spelling_at`.
        if syntax.namespaced? && (stale = bare_spelling_at(bytes, i + plen, n, snap))
          return Refused.new(Refusal::BareSpelling, stale[0], stale[1])
        end
        buf << prefix
        i += plen
      end
      String.new(buf.to_slice)
    end

    # The bare NAME behind a sigil that opened nothing, when one of this rule's tables holds it —
    # and therefore the one spelling in a replacement that is almost certainly STALE rather than
    # literal.
    #
    # A replacement is a REFERENCE by construction: it is the one column in the product whose whole
    # purpose is to inject a value, and `$$NAME` is how an operator writes a literal `$NAME` there.
    # So a bare `$SESSION` under the namespaced grammar is not a collision to protect — it is a rule
    # the grammar moved out from under, and there are two ways to get one that no load-time
    # migration can reach:
    #
    #   * a GLOBAL rule naming a PROJECT var or an extract rule. `Settings.load` re-spells the
    #     global rules with only the global env var names to go on — no project is open — so a rule
    #     naming a project-scoped name stays bare. `EnvMigration.reconcile` NAMES it once a project
    #     is open and deliberately does not rewrite it, because nothing records which grammar the
    #     rules are in and a second project would re-spell an already-re-spelled replacement.
    #   * a rule that was inert and became live: an operator adds an env var or an extract rule
    #     whose name some rule's replacement already spells bare.
    #
    # Shipping the literal bytes is the worst of the three answers, and it is what used to happen,
    # with no event. `$SESSION` in an `Authorization` header puts eight known-wrong characters on
    # EVERY proxied request, silently, for as long as the rule is enabled — the same argument that
    # makes an unbound declared name a refusal here rather than a literal. So the rule does not
    # apply and the event names the re-spelling.
    #
    # BIND is tested first, for the reason `EnvMigration.route` gives: a bare replacement resolved
    # against `Env.display_vars`, where the binding values are layered OVER the env vars. And the
    # BIND half is `SubstSnapshot#binds?`, which counts a name the ACTIVE SLOT CLAIMS as well as one
    # an enabled rule declares — the half the `Refusal` enum's own comment already promised. A slot
    # written through `--identities FILE` or MCP `create_session_slot` names bindings the project may
    # not hold yet, and a rule replacement spelling one of those bare was shipping the literal.
    private def bare_spelling_at(bytes : Bytes, at : Int32, n : Int32,
                                 snap : SubstSnapshot) : {String, Env::Namespace}?
      parsed = Env.read_key_bytes?(bytes, at, n)
      return nil unless parsed
      name = parsed[0]
      return {name, Env::Namespace::Bind} if snap.binds?(name)
      return {name, Env::Namespace::Env} if snap.env.has_key?(name)
      # Last, so an env var of the same name is the remedy named: a disabled writer's name is
      # still a binding's, and spelled bare it used to slip past as a literal.
      return {name, Env::Namespace::Bind} if snap.withheld.includes?(name)
      nil
    end

    # One token of a replacement, written to `buf` — or the Refusal that stops the rule applying
    # at all. Answers how many bytes it consumed.
    #
    # Declared by an extract rule but not bound yet → the rule must not apply.
    #
    # The send seams stopped refusing on this (see `Env.unbound`): everywhere else a `$NAME` with
    # no value is a literal on the wire. This one stays, and it is not the same disposition
    # wearing a different hat:
    #
    #   * It is a rule-scoped SKIP, not a send refusal. Nothing is blocked — the message reaches
    #     the origin, just unrewritten. The policy that changed was about gori refusing to send
    #     bytes the operator authored; here it sends them.
    #   * A `replacement` is a REFERENCE by construction. It is the one field in the product whose
    #     only purpose is to inject a value, so there is no captured-body collision to protect:
    #     nobody's GraphQL document lands in this column by accident. Emitting the seven
    #     characters `$SESSION` into an `Authorization` header instead would put a known-wrong
    #     credential on EVERY proxied request, silently, for as long as the rule is enabled.
    #   * The two halves of the policy that actually matter against a collision are already here
    #     and predate it: `$$` is the escape (in `substitute`), and a name that is neither a var
    #     nor declared stays LITERAL (below).
    #
    # Both refusals belong to the BINDING layer alone: under the namespaced grammar an `$ENV.X` is
    # the operator's own bytes (P7) and resolves or stays literal, never refuses.
    # `report_refused` writes one warn event per (rule, binding revision) naming it.
    private def emit_token(buf : IO::Memory, bytes : Bytes, at : Int32, found : Env::Found,
                           snap : SubstSnapshot, prefix : String, plen : Int32,
                           syntax : Env::Syntax, regex : Bool, head : Bool) : Int32 | Refused
      key = found.name
      vars = snap.table_for(found.ns)
      declared = snap.declarable?(found.ns) ? snap.declared : EMPTY_DECLARED
      # A disabled writer's name skips the rule too, rather than going out as a literal `$NAME`.
      withheld = snap.declarable?(found.ns) ? snap.withheld : EMPTY_DECLARED
      if !vars.has_key?(key) && (declared.includes?(key) || withheld.includes?(key))
        return Refused.new(Refusal::Unbound, key)
      end
      return Refused.new(Refusal::Boundary, key) if head && forges_boundary?(vars, declared, key)
      if val = vars[key]?
        buf << (regex ? Rules.escape_backrefs(val) : val)
        return found.width
      end
      # A key that is neither a var nor a declared binding stays LITERAL — `Env.expand`'s
      # documented contract, and the meaning every pre-existing rule already had. Refusing here
      # instead would be a one-way door on a persisted, operator-authored table.
      #
      # BARE re-enters the scan just past the sigil (`$AB` retries at `A`); NAMESPACED consumes the
      # whole `$NS.NAME`, which has nothing inside it that could open a second token.
      w = found.miss_width(plen, syntax)
      buf.write(bytes[at, w])
      w
    end

    # Whether resolving `key` here would write a boundary-forging value into a HEAD, in which
    # case the rule must not apply at all — the same disposition an unbound name gets, and for
    # a stronger reason. A server-controlled `abc\r\nX-Admin: true` in a `SetHeader`
    # replacement becomes two header lines the origin reads as its own. Only for a BINDING
    # (`declared`): an env var is the operator's own bytes and stays byte-exact (P7), and only
    # in the head — the same value in a BODY replacement forges nothing, which is the designed
    # case `Env.expand_bindings` documents.
    private def forges_boundary?(vars : Hash(String, String), declared : Array(String),
                                 key : String) : Bool
      return false unless declared.includes?(key)
      (v = vars[key]?) ? Bindings.boundary_forging?(v) : false
    end

    # Double every backslash so a substituted value cannot be read as a capture reference
    # by `String#gsub(Regex, String)`. `gsub(String, String)` interprets nothing, so this is
    # applied to the regex path alone.
    #
    # Byte-scanned, not `value.gsub("\\", "\\\\")`: a 1-byte `String` needle makes `gsub`
    # delegate to the `Char` overload, which walks the value with `each_char` and rewrites
    # any invalid UTF-8 byte to U+FFFD — three wire bytes for one. A `value` bound from
    # `TokenExtract.position` is exactly the case this bites: it is `String.new`'d
    # unscrubbed off a captured byte range (see the comment there), so it can carry
    # arbitrary bytes on the way into a regex-rule replacement.
    def self.escape_backrefs(value : String) : String
      bytes = value.to_slice
      return value unless bytes.includes?(0x5C_u8)
      buf = IO::Memory.new(bytes.size + 8)
      bytes.each do |b|
        buf.write_byte(0x5C_u8) if b == 0x5C_u8
        buf.write_byte(b)
      end
      String.new(buf.to_slice)
    end

    # Env vars + currently-bound bindings, plus the declared-name list, cached until either
    # moves. `Env.expand`'s default argument rebuilds a merged Hash on EVERY call
    # (`env.cr`, and `highlight.cr` already carries a comment warning about it) — and this
    # runs on the proxy path per message per matching rule, so calling `display_vars` here
    # would be a per-message allocation. `Env.bump_highlight_rev` fires on a settings load,
    # a project env write, a rule edit and every rebind, which is exactly the set of events
    # that can move either half.
    private def subst_snapshot : SubstSnapshot
      erev = Env.highlight_rev
      brev = Env.binding_rev
      cached = @subst_snap
      if cached.nil? || erev != @subst_env_rev || brev != @subst_binding_rev
        # All three tables on the same revision keys, because the grammar can change under a
        # running process (`Settings.env_syntax=` bumps `highlight_rev` for exactly that reason)
        # and a snapshot holding only the merged one would then route `$ENV.X` through a table
        # that also carries the bindings.
        cached = SubstSnapshot.new(Env.display_vars, Env.effective_vars, Env.binding_values,
          Env.declared_bindings, Env.active_slot_claims, Env.withheld_bindings)
        @subst_snap = cached
        @subst_env_rev = erev
        @subst_binding_rev = brev
      end
      cached
    end

    # The tables one `substitute` pass resolves against.
    #
    # BARE has one merged table (`display`) and a name is a BINDING iff an extract rule declares
    # it — the shape that shipped. NAMESPACED reads the namespace off the token instead, so an
    # `$ENV.SESSION` cannot pick up a bound value and a `$BIND.SESSION` cannot pick up an env var
    # of the same name.
    record SubstSnapshot,
      display : Hash(String, String),
      env : Hash(String, String),
      bind : Hash(String, String),
      declared : Array(String),
      claimed : Array(String) = EMPTY_DECLARED,
      # Names only a disabled extract rule declares (`Layer#withheld`). Read by the Unbound skip
      # alone: `declared` also decides the boundary refusal and the bare-spelling remedy, where an
      # env var of the same name is the operator's own bytes, not a binding.
      withheld : Array(String) = EMPTY_DECLARED do
      # Exhaustive over the namespace set rather than `ns.bind? ? bind : env`: a two-way branch
      # answers for a THIRD namespace by resolving it out of the env vars, silently, which is the
      # one failure the namespaces exist to remove.
      def table_for(ns : Env::Namespace?) : Hash(String, String)
        return display if ns.nil?
        case ns
        in Env::Namespace::Env  then env
        in Env::Namespace::Bind then bind
        in Env::Namespace::Gen  then Env::EMPTY_VARS
        end
      end

      # Whether a name in this namespace can be DECLARED-but-unbound — the rule-scoped skip and
      # the boundary refusal both belong to the binding layer alone.
      def declarable?(ns : Env::Namespace?) : Bool
        ns.nil? || ns.declarable?
      end

      # Whether the BINDING half owns this name at all — an enabled extract rule declares it, the
      # active session slot claims it, or it is bound right now. The claim is the half
      # `bare_spelling_at` was missing: `--identities FILE` and MCP `create_session_slot` write
      # slots whose `rules` name bindings the project does not have yet, and `Env.slot_literals`
      # has always counted such a name as a reference.
      def binds?(name : String) : Bool
        bind.has_key?(name) || declared.includes?(name) || claimed.includes?(name)
      end
    end

    # A namespace that cannot be declared gets this instead of `snap.declared`, so `substitute`
    # stays one branch-free expression rather than two copies of the refusal pair.
    EMPTY_DECLARED = [] of String

    # One warn event per (rule, binding revision): a rule injecting an unbound `$SESSION`
    # into every proxied request would otherwise write one row per message. The value is
    # never in the message — only the rule, the name and, for a boundary refusal, which byte
    # class was found, which is what #491 asked for.
    #
    # Keyed on `Env.binding_rev` and not latched forever, so the report self-resets exactly
    # when it becomes news again: that revision moves on every rebind, every clear and every
    # extract-rule edit, which is the whole set of events that can change either answer.
    private def report_refused(rule : Store::MatchRule, refused : Refused) : Nil
      brev = Env.binding_rev
      if brev != @unbound_reported_rev
        @unbound_reported_rev = brev
        @unbound_reported.clear
      end
      return unless @unbound_reported.add?({rule.scope, rule.id})
      case refused.reason
      in Refusal::Unbound
        report_unbound(rule, refused.key)
      in Refusal::Boundary
        classes = Bindings.boundary_bytes(subst_snapshot.bind[refused.key]? ||
                                          subst_snapshot.display[refused.key]? || "")
        # Empty only if the value changed between the refusal and here, which is a rebind and
        # therefore a new revision — say nothing rather than name a byte class that is no
        # longer in the value.
        return if classes.empty?
        not_applied(rule, "bindings", "boundary_refused",
          "#{Env.token_list([refused.key], ns: Env::Namespace::Bind)}'s value " \
          "carries #{Rules.and_list(classes)} and would forge a message boundary in a header " \
          "(the value is still bound — a body-scoped rule can carry it)")
      in Refusal::BareSpelling
        report_bare_spelling(rule, refused)
      in Refusal::NotJson
        not_applied(rule, "rewriter", "json_value_refused",
          "its value is not one JSON value once " \
          "its references resolve (a bound string goes inside quotes: \"$BIND.NAME\")")
      end
    end

    # Whether a refused rule had anything to do in `text`. Asked only for a caller that collects
    # `skipped`, which would be told on every send about a rule that never matches; the proxy
    # path keeps its one event per binding revision and pays for no scan.
    private def reportable?(text : String, rule : Store::MatchRule, report : Bool) : Bool
      return report unless report && @skipped
      case rule.op
      when .add_header?, .set_header? then true
      when .json?
        steps = JsonPath.parse(rule.pattern)
        !steps.is_a?(String) && !JsonSpans.edit(text.to_slice, steps, "null").nil?
      else
        return text.includes?(rule.pattern) unless rule.match_kind.regex?
        rx = SafeRegexp.compile(rule.pattern)
        SafeRegexp.within_budget(rule.pattern, text.bytesize) { rx.matches?(text) }
      end
    rescue
      false # a pattern that cannot run touches nothing, as in `apply_rule`
    end

    private def not_applied(rule : Store::MatchRule, category : String, kind : String, why : String) : Nil
      @skipped.try(&.<<(Skipped.new(rule, why)))
      @store.insert_event(category, kind, "warn",
        "rewrite rule #{(rule.name.presence || rule.pattern).inspect} not applied: #{why}")
    end

    # `report_refused`'s BareSpelling sentence.
    private def report_bare_spelling(rule : Store::MatchRule, refused : Refused) : Nil
      ns = refused.ns || Env::Namespace::Env
      bare = Env.spell(refused.key, ns, Env::Syntax::Bare)
      # The remedy is the SPELLING, so the message carries both of them: the one that resolves,
      # and the escape for an operator who really did mean those bytes as text.
      #
      # A PIPE rule's `replacement` is an argv, not text spliced into a message, and the names an
      # operator writes into one are overwhelmingly shell-shaped — `$HOME`, `$PATH`, `$TMPDIR`.
      # There is no shell here (`ProcessHook.parse_argv` tokenizes and `pipe_argv` resolves per
      # element), so gori cannot know which was meant; prescribing the re-spelling as THE fix told
      # an operator to inject a gori variable where they had written a shell one. Both, with the
      # escape named first for that kind of rule.
      remedy =
        if rule.op.pipe?
          "this is a command argv and there is no shell here — escape it as " \
          "#{Env.spell_escaped(refused.key, ns, Env::Syntax::Bare)} if the literal " \
          "#{bare} is what you meant, or write #{Env.spell(refused.key, ns)} to inject " \
          "gori's value"
        else
          "write #{Env.spell(refused.key, ns)} to inject the value, or " \
          "#{Env.spell_escaped(refused.key, ns, Env::Syntax::Bare)} to inject the text"
        end
      # A disabled writer's name (`Layer#withheld`): the re-spelling alone would be refused again.
      disabled = ns.bind? && Env.withheld_bindings.includes?(refused.key) ? "; its extract rule is disabled, so enable it too" : ""
      not_applied(rule, "bindings", "bare_spelling",
        "#{bare} is the bare spelling and this install reads " \
        "#{EnvMigration.spelling(Env::Syntax::Namespaced)} — #{remedy}#{disabled}")
    end

    # `report_refused`'s Unbound sentence: a declared name with no value yet, or a name whose
    # extract rule is disabled (`Layer#withheld`).
    private def report_unbound(rule : Store::MatchRule, key : String) : Nil
      # `key` and `unbound` both answer in BARE names (they index the binding table); the
      # SPELLING is applied here, and it is the BIND namespace's by construction — this refusal
      # exists only for a binding.
      names = Env.unbound(rule.replacement)
      if names.empty? && Env.withheld_bindings.includes?(key)
        not_applied(rule, "bindings", "unbound",
          "the extract rule declaring " \
          "#{Env.token_list([key], ns: Env::Namespace::Bind)} is disabled")
        return
      end
      return if names.empty?
      not_applied(rule, "bindings", "unbound",
        "#{Env.token_list(names, ns: Env::Namespace::Bind)} is not bound yet")
    end

    # "CR" / "CR and LF" / "CR, LF and NUL". Small enough that reaching for a helper module
    # would cost more than it saves, and the refusal above is its only caller.
    def self.and_list(items : Array(String)) : String
      return items.first? || "" if items.size <= 1
      "#{items[0..-2].join(", ")} and #{items[-1]}"
    end

    # The EOL to give a header line this code ADDS — CRLF for real HTTP, LF as a fallback so
    # a hand-authored / test head still round-trips. It answers for the head as a WHOLE, which
    # is all a new line needs; existing lines keep whatever spelling they arrived with, which
    # is `head_lines`' job.
    private def eol_of(text : String) : String
      text.includes?("\r\n") ? "\r\n" : "\n"
    end

    # `head` split at its LINE breaks, every line still carrying its own trailing `\r` when it
    # had one. The last element is the remainder after the final newline (usually ""), not a
    # line.
    #
    # Splitting on LF and keeping the CR is the whole point. A head is SUPPOSED to be CRLF the
    # whole way down, but a bare-LF header line is exactly the shape a request-smuggling probe
    # puts on the wire — and gori is the tool an operator points at those. The three ops below
    # used to split on `eol_of`, one answer for the whole head, so a single bare-LF break made
    # them read two headers as one "line":
    #
    #   `GET / HTTP/1.1\r\nHost: a\nX-Keep: 1\r\n\r\n`
    #     remove_header "Host"  dropped `X-Keep: 1` with it
    #     set_header    "Host"  overwrote `X-Keep: 1` out of existence
    #
    # …and a head whose terminator was `\n\n` while a CRLF appeared earlier had
    # `add_header`'s `rindex("\r\n\r\n")` miss, so the new header was appended AFTER the blank
    # line — into the BODY, where the origin never reads it as a header at all. All three are
    # silent: the operator sees a rule that "ran" and a header that is gone, or absent.
    private def head_lines(head : String) : Array(String)
      head.split('\n')
    end

    # Whether a `head_lines` entry is a BLANK line: empty, or the lone `\r` such an entry keeps
    # when the head is CRLF-delimited. Everything else below reads the entry as-is — a `:` and
    # the field name in front of it both sit before the trailing CR, so nothing has to chomp it
    # off (and allocate a second String per header line on a per-message path) to find them.
    private def blank_line?(line : String) : Bool
      line.empty? || line == "\r"
    end

    # Whether a `head_lines` entry is an obs-fold CONTINUATION — a line whose first byte is SP
    # or HTAB. RFC 9112 §5.2 makes it part of the PREVIOUS field's value, not a header of its
    # own, and that is the SECOND line view one message carries: `head_lines` sees N lines where
    # the field parser sees fewer fields. The two ops below used to read every line as a header,
    # which broke both ways at once —
    #
    #   `HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'self';\r\n script-src 'none'\r\n`
    #     remove_header "Content-Security-Policy"  left ` script-src 'none'` behind as the FIRST
    #     header line, i.e. gori manufactured a malformed head out of a well-formed one; the same
    #     orphan under a `set_header Content-Length: 3` unfolds to `3 5` in a lenient recipient.
    #
    #   `HTTP/1.1 200 OK\r\nX-Note: hello\r\n X-Inner: folded\r\n`
    #     set_header "X-Inner"  matched the CONTINUATION (`ln[0, ci].strip` erases the leading
    #     SP), so `found` went true, the operator's header was never added to the wire at all,
    #     and `X-Note`'s value was rewritten in its place. Silent on both counts.
    #
    # Reachable on the RESPONSE leg: the request leg raises on `Http1.obfuscated_header?` in
    # `Codec::Body.request_framing` and re-pins CL/TE in `restore_framing_headers` afterwards,
    # while `apply_response_rewrite` has no counterpart and `Http1.framing_ambiguous?` only ever
    # compares the FRAMING headers. `Env.fold_or_blank?` refuses a folded Content-Length edit for
    # exactly this reason; this is the same rule, kept by the ops rather than by a refusal.
    #
    # First BYTE, not `starts_with?(' ')`: a header line is captured bytes and can be invalid
    # UTF-8 (obs-text in the value it continues), where char iteration answers about U+FFFD.
    private def fold_line?(line : String) : Bool
      return false if line.empty?
      b = line.to_slice[0]
      b == 0x20_u8 || b == 0x09_u8
    end

    # Where the blank line that TERMINATES the head sits in `head_lines`, or nil when the head
    # carries none — the preview path splits the separator off (`split_message`) and a
    # hand-authored sample may simply not have one. Index 0 is the start line and the trailing
    # element is the remainder after the last newline, so neither is a candidate.
    private def terminator_index(lines : Array(String)) : Int32?
      (1...lines.size - 1).find { |i| blank_line?(lines[i]) }
    end

    # Append `Name: value` as the LAST header, just before the terminating blank line. If the
    # head has no blank-line terminator, append at the end.
    private def head_add_header(head : String, name : String, value : String) : String
      eol = eol_of(head)
      line = "#{name}: #{value}"
      lines = head_lines(head)
      if i = terminator_index(lines)
        lines.insert(i, eol == "\r\n" ? "#{line}\r" : line)
        lines.join('\n')
      elsif head.ends_with?('\n')
        "#{head}#{line}#{eol}"
      else
        "#{head}#{eol}#{line}"
      end
    end

    # Replace the value of every header named `name` (case-insensitive, original casing and
    # the line's own terminator kept); if none exists, append it (upsert). The start line and
    # blank lines are left untouched.
    #
    # An obs-fold continuation of the field being set is part of the VALUE being replaced, so it
    # goes with it (`fold_line?`). One of any other field is carried through untouched, and is
    # never tested for the name.
    private def head_set_header(head : String, name : String, value : String) : String
      target = name.downcase
      found = false
      in_target = false
      out = [] of String
      head_lines(head).each_with_index do |ln, i|
        if i == 0 || blank_line?(ln)
          in_target = false
          out << ln
        elsif fold_line?(ln)
          # Part of the field ABOVE, whatever it is: dropped with a replaced value, kept with
          # every other one. Never a name.
          out << ln unless in_target
        elsif (ci = ln.index(':')) && ln[0, ci].strip.downcase == target
          found = true
          in_target = true
          out << (ln.ends_with?('\r') ? "#{ln[0, ci]}: #{value}\r" : "#{ln[0, ci]}: #{value}")
        else
          in_target = false
          out << ln
        end
      end
      found ? out.join('\n') : head_add_header(head, name, value)
    end

    # Drop every header line named `name` (case-insensitive), and with it every obs-fold
    # continuation of that field — a continuation left behind becomes a header line of its own
    # in the head gori writes back, which is a malformed head manufactured out of a valid one.
    # The start line (index 0) and any blank lines are always kept, so the head stays
    # well-formed.
    private def head_remove_header(head : String, name : String) : String
      target = name.downcase
      kept = [] of String
      dropping = false
      head_lines(head).each_with_index do |ln, i|
        if i == 0 || blank_line?(ln)
          dropping = false
          kept << ln
        elsif fold_line?(ln)
          kept << ln unless dropping # continues the field above, so it shares its fate
        elsif (ci = ln.index(':')) && ln[0, ci].strip.downcase == target
          dropping = true # drop this header
        else
          dropping = false
          kept << ln
        end
      end
      kept.join('\n')
    end

    private def host_matches?(glob : String, host : String) : Bool
      Rules.host_matches?(glob, host)
    end

    # Does `host` satisfy a rule's host glob? Empty = all hosts. A glob with `*` is an
    # anchored wildcard (`*.example.com`); without `*` it matches the host ITSELF or any
    # SUBDOMAIN of it, case-insensitively (`example.com` matches `example.com` and
    # `api.example.com`, but not `xexample.com` or `example.com.evil.net`).
    #
    # Exposed on the class because an extract rule (#501) carries the same host glob and
    # must mean the same thing by it — an operator who learned the dialect in the Rewriter's
    # `rules` sub-tab types it again two sub-tabs over. NOT `HostPattern`, which is Scope's
    # separate suffix-matching dialect.
    #
    # DNS LABEL boundaries, not a raw substring. The dialect's intent is "this host and
    # its subdomains" — the doc's own example is `example.com` matching `api.example.com`
    # — but `includes?` also matched anything that merely CONTAINED the string, so a rule
    # scoped to `alpha.test` fired on `xalpha.test`, `alpha.testing.com` and
    # `alpha.test.evil.com`. This gate backs EVERY rule op (body, ws, short_circuit, head
    # and header) and the extract rules that mint session bindings, so on a tool whose
    # rules inject credentials (`SetHeader $SESSION`) or answer requests itself
    # (`short_circuit`) that over-match sends the operator's secret to, or fakes a
    # response for, a host they never scoped — one an attacker can simply register.
    # `*` stays the explicit wildcard for anything wider.
    #
    # Both sides go through `HostPattern.normalize`: `acme.test.` is the same name as
    # `acme.test` to every resolver, so without the fold a short_circuit block rule for
    # `acme.test` failed OPEN on the dotted spelling (and `[::1]` missed a `::1` glob).
    def self.host_matches?(glob : String, host : String) : Bool
      glob.empty? || HostGlob.of(glob).matches?(HostPattern.normalize(host))
    end

    # Why a rewrite or extract rule's host glob can never match, or nil. `host_matches?` is
    # handed the BARE request host (the proxy strips the port first), so a glob copied with its
    # port, scheme or path was stored as an enabled rule that never fired, which for a
    # short_circuit block is a block that fails open (#1676). Judged at write time by every
    # surface (and `create`/`update`/`Bindings#validate` refuse it); stored rows are not
    # re-judged, so how they match is unchanged. An unbracketed glob with two or more colons is
    # an IPv6 literal, never host:port.
    def self.host_error(glob : String) : String?
      return "host #{glob.inspect} must not include a scheme; give the host alone" if glob.includes?("://")
      return "host #{glob.inspect} must not include a path; give the host alone" if glob.includes?('/')
      port = glob.starts_with?('[') ? !glob.ends_with?(']') : glob.count(':') == 1
      return "host #{glob.inspect} must not include a :port; a rule matches the host on every port" if port
      nil
    end

    # --- preview (shared by the Rewriter tab's test row + the MCP preview_rule tool) ---

    RULE_PREVIEW_SCAN = 500

    # Cap the body bytes pulled per flow for a BODY rule preview: this runs on the
    # interactive keystroke path, so never fetch multi-MiB bodies. Head/header rules read
    # no body at all (body_max: 0). A body match past the cap is missed — acceptable since
    # the preview is already documented as approximate.
    RULE_PREVIEW_BODY_MAX = 64 * 1024

    # Cap the captured WS messages read per flow for a `part: ws` preview, for the same
    # keystroke-path reason: a chatty socket can hold thousands of rows. The MOST RECENT
    # ones are read (`Store#ws_messages`'s `limit` semantics), which is what an operator
    # tuning a rule is looking at.
    RULE_PREVIEW_WS_MAX = 50

    # `skipped`: flows left out of `scanned` because a json rule would only see a cut body
    # (`json_body_cut?`). `capped`: the scan read its full `limit` of rows and older flows exist
    # that it never looked at. `total > scanned` cannot say that on its own: a skip also widens the gap,
    # and every surface read it as "scan capped" (#1699).
    record Preview, scanned : Int32, matched : Int32, total : Int64, skipped : Int32 = 0, capped : Bool = false

    # How many of up to `limit` recent stored flows a candidate rule WOULD affect, by
    # replaying the SAME transform the live proxy uses (so regex / header ops / host-scope
    # are all reflected). Nothing is written. Approximate: a body is read as the proxy's rule
    # sees it (de-chunked; a compressed one is refused there and so here), but only its first
    # RULE_PREVIEW_BODY_MAX bytes.
    def preview(rule : Store::MatchRule, limit : Int32 = RULE_PREVIEW_SCAN) : Preview
      scanned = 0
      matched = 0
      skipped = 0
      # Head/header rules never touch the body, so fetch head-only; a body rule reads its own
      # side alone and caps the bytes (one past the cap, to tell a cut body). Without this the
      # preview pulled every flow's FULL request+response body into memory per keystroke,
      # stalling proportionally to stored body size.
      cap = rule.part.body? ? RULE_PREVIEW_BODY_MAX + 1 : 0
      request_max, response_max = rule.target.request? ? {cap, 0} : {0, cap}
      rows = @store.recent_flows(limit, nil)
      rows.each do |row|
        # The row names the host, so a flow the rule is not scoped to is a miss before anything
        # of it is read.
        unless host_matches?(rule.host, row.host)
          scanned += 1
          next
        end
        detail = @store.get_flow(row.id, body_max: request_max, response_body_max: response_max)
        next unless detail
        if json_body_cut?(rule, detail)
          skipped += 1
          next
        end
        scanned += 1
        matched += 1 if rule_affects?(rule, detail)
      end
      total = @store.count
      Preview.new(scanned, matched, total, skipped, rows.size >= limit && total > rows.size)
    end

    # Whether applying `rule` to the relevant part of `detail` would change its bytes — or,
    # for a short-circuit rule, whether it would have ANSWERED that flow instead of letting
    # it reach the origin. Same question the preview line asks of every other op ("how many
    # of your recent flows does this touch"), and the more useful one for a stub: it tells
    # the operator what they are about to stop sending.
    # The preview's half of `short_circuit`'s claim: the pattern, plus a `dir` rule's path
    # prefix. Deliberately NOT the filesystem — a preview asks which requests the rule would
    # take, and whether the file happens to exist right now is the request-time answer.
    private def stub_would_claim?(rule : Store::MatchRule, head : Bytes) : Bool
      return false unless stub_matches?(rule, String.new(head))
      return true unless rule.respond.dir?
      target = Proxy::Codec::Http1.gate_target(Proxy::Codec::Http1.parse_request_head(head))
      !RuleStub::MapLocal.claimed_rest(target, rule.args.strip_prefix).nil?
    end

    private def rule_affects?(rule : Store::MatchRule, detail : Store::FlowDetail) : Bool
      return false if rule.inert?
      return stub_would_claim?(rule, live_request_head(detail)) if rule.op.short_circuit?
      return false if rule.op.header? && !rule.part.head?
      return ws_rule_affects?(rule, detail) if rule.part.ws?
      bytes = flow_part_bytes(detail, rule)
      return false unless bytes
      return pattern_matches?(rule, String.new(bytes)) if rule.op.pipe?
      return replace_affects?(rule, bytes) if rule.op.replace?
      apply_rule(String.new(bytes), rule, rule.target, rule.part, detail.row.host, report: false).to_slice != bytes
    end

    # Whether a `Replace` would change `bytes`, answered at the first occurrence that differs
    # from its replacement. Building the whole result to compare it is what a short pattern cost:
    # the first letter typed into the editor matches thousands of times in every body.
    private def replace_affects?(rule : Store::MatchRule, bytes : Bytes) : Bool
      repl = replacement_for(rule)
      return false if repl.is_a?(Refused)
      return repl != rule.pattern && !AsciiBytes.index(bytes, rule.pattern.to_slice).nil? unless rule.match_kind.regex?
      text = String.new(bytes)
      rx = SafeRegexp.compile(rule.pattern)
      SafeRegexp.within_budget(rule.pattern, text.bytesize) do
        next text.gsub(rx, repl) != text if repl.includes?('\\') # a capture reference
        changed = false
        text.scan(rx) { |m| break changed = true if m[0] != repl }
        changed
      end
    rescue
      false # a pattern that cannot run changes nothing, as in `apply_rule`
    end

    # A pipe rule is counted by whether its PATTERN matches, not by whether the transform
    # changes the bytes — the only question the other ops can answer without running anything.
    #
    # This is the one place the preview deliberately answers a NARROWER question than the wire
    # does, and the reason is arithmetic: `preview` replays a candidate rule over
    # RULE_PREVIEW_SCAN (500) recent flows on the rule editor's keystroke path, and "does the
    # output differ" for a pipe rule means SPAWNING THE OPERATOR'S COMMAND ONCE PER FLOW. Five
    # hundred processes per keystroke is not a preview, it is a fork bomb with a text field in
    # front of it — and it would run a side-effecting script (that is what a hook IS) five
    # hundred times over traffic the operator only asked to look at. So the row counts the
    # flows the command would be RUN ON, which is the honest thing to say about a rule whose
    # output nobody can predict from the row.
    #
    # No preview surface runs a pipe rule at all: the OUTPUT pane's single-sample transform
    # passes `run_hooks: false` for the same reason one notch louder (it recomputes per keystroke) and
    # says so in the pane. A pipe rule is tried on the wire, not in a preview.
    private def pattern_matches?(rule : Store::MatchRule, text : String) : Bool
      if rule.match_kind.regex?
        rx = SafeRegexp.compile(rule.pattern)
        SafeRegexp.within_budget(rule.pattern, text.bytesize) { rx.matches?(text) }
      else
        !AsciiBytes.index(text.to_slice, rule.pattern.to_slice).nil?
      end
    rescue
      false
    end

    # The `part: ws` half of `rule_affects?`. A WS rule's subject is not in `FlowDetail` at
    # all — the messages live in their own table — so the preview reads them from
    # `Store#ws_messages`, which is the same projection the detail view and export show.
    # Only a 101 flow can have any, so a non-upgrade flow costs no query.
    #
    # The three filters here are exactly the live relay's: direction from the rule's target,
    # text opcode only (a binary message is never rewritten, so counting it would promise a
    # match the proxy will not make), and valid UTF-8. A frame gori injected (#1630) is skipped
    # for the same reason: `Live.inject` bypasses Match & Replace, so no rule ever touched it.
    private def ws_rule_affects?(rule : Store::MatchRule, detail : Store::FlowDetail) : Bool
      return false unless detail.row.status == 101
      want_out = rule.target.request?
      @store.ws_messages(detail.row.id, RULE_PREVIEW_WS_MAX).any? do |msg|
        next false unless msg.text? && !msg.injected?
        next false unless (msg.direction == "out") == want_out
        text = String.new(msg.payload)
        next false unless text.valid_encoding?
        next pattern_matches?(rule, text) if rule.op.pipe? # see `pattern_matches?`
        apply_rule(text, rule, rule.target, Store::RulePart::Ws, detail.row.host, report: false).to_slice != msg.payload
      end
    end

    # The request head as the proxy matches rules against it: a plain-HTTP forward-proxy flow
    # is recorded with the client's absolute-form line (`GET http://h/p`), but every rule runs
    # on the origin-form head the proxy forwards (`GET /p`). A matching copy only; the stored
    # bytes are untouched (P7). A target the proxy could not parse was refused before any rule
    # ran, so its recorded head is as good as any.
    private def live_request_head(detail : Store::FlowDetail) : Bytes
      Proxy::Codec::Http1.origin_form_head(Proxy::Codec::Http1.parse_request_head(detail.request_head))
    rescue URI::Error | OverflowError
      detail.request_head
    end

    private def flow_part_bytes(detail : Store::FlowDetail, rule : Store::MatchRule) : Bytes?
      if rule.target.request?
        rule.part.head? ? live_request_head(detail) : live_body(detail.request_head, detail.request_body)
      else
        rule.part.head? ? detail.response_head : live_body(detail.response_head, detail.response_body)
      end
    end

    # A stored body as the proxy's body rule sees it (`ClientConn#apply_body_rewrite`): the
    # entity of a chunked one, and nothing for a compressed one, which the proxy refuses to
    # rewrite. Read off the stored wire form, it never matched a json op on a chunked body.
    private def live_body(head : Bytes?, body : Bytes?) : Bytes?
      return body if head.nil? || body.nil? || body.empty?
      return nil if Proxy::Codec::ContentDecode.content_encoded?(head)
      Proxy::Codec::ContentDecode.decode(head, body)[0] || body
    end

    # A json op answers for the WHOLE body or not at all, so a body cut short (past the
    # preview's cap, or by the capture's) reads as "no match" where the proxy, holding all of
    # it, may well edit it. Such a flow is left out of `scanned` rather than counted a miss.
    private def json_body_cut?(rule : Store::MatchRule, detail : Store::FlowDetail) : Bool
      return false unless rule.op.json? && rule.part.body?
      side = rule.target.request? ? :request : :response
      body = side == :request ? detail.request_body : detail.response_body
      detail.body_truncated?(side) || (body.try(&.size) || 0) > RULE_PREVIEW_BODY_MAX
    end

    private def refresh : Nil
      adopt(Rules.merged(@store))
    end

    private def adopt(fresh : Array(Store::MatchRule)) : Nil
      # The pipe-failure suppression goes with the snapshot it was about. An edited rule is a
      # different rule as far as "have I already said this" is concerned: repointing a broken
      # command at a working one and back would otherwise stay silent the second time.
      @mutex.synchronize do
        @rules = fresh
        @revision &+= 1
        @hook_reported.clear
      end
      @req_head_count.set(active_count(fresh, Store::RuleTarget::Request, part: Store::RulePart::Head))
      @resp_head_count.set(active_count(fresh, Store::RuleTarget::Response, part: Store::RulePart::Head))
      @req_body_count.set(active_count(fresh, Store::RuleTarget::Request, part: Store::RulePart::Body))
      @resp_body_count.set(active_count(fresh, Store::RuleTarget::Response, part: Store::RulePart::Body))
      @ws_out_count.set(active_count(fresh, Store::RuleTarget::Request, part: Store::RulePart::Ws))
      @ws_in_count.set(active_count(fresh, Store::RuleTarget::Response, part: Store::RulePart::Ws))
      @short_circuit_count.set(stub_count(fresh))
      # An edit may have repointed a rule at a different file; the cache is keyed by path and
      # revalidated per read, so this only drops entries no rule refers to any more.
      @stub_bodies.clear
      @dir_roots_mutex.synchronize { @dir_roots.clear }
    end
  end
end
