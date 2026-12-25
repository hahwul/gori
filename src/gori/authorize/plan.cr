require "../host_overrides"
require "../outbound"
require "../ql"
require "../scope"
require "../store"
require "./engine"
require "./identity"
require "./object_ids"
require "./sweep"
require "./passive"
require "./signed_out"
require "../plural"

module Gori::Authorize
  # Why one option set cannot become a runnable authorize run.
  #
  # The builder never writes the user-facing sentence: every surface phrases these in its
  # own idiom (`gori run authorize: name a flow id or --query` vs the TUI's `Send to
  # Authorize from History to begin`), and those strings are part of each surface's
  # contract. So `reason` is the machine-readable fact and the `message` here is only a
  # fallback for a caller that has nothing better to say.
  #
  # EVERY MEMBER ADDED HERE OBLIGATES AN ARM IN `gori run authorize` AND ONE IN THE MCP
  # `authorize_*` TOOLS — both switch on this exhaustively (`case … in`), so a new member is
  # a compile error until each has an answer and a next thing to type. (The TUI tab does not
  # appear here: its queue is live view state rather than an options set, so it makes the same
  # refusals against the view — see `AuthorizeController#comparable_batch`.) Keep the set as
  # small as the real failure modes require.
  class PlanError < Exception
    enum Reason
      # No selection at all: neither a flow id nor a query. (A usage mistake, not an empty
      # result — see `NoFlows`.)
      NoTarget
      # A selection was given and resolved to zero flows: unknown/pruned ids, or a query
      # that matched nothing. `detail` = the query, when one was the selector.
      NoFlows
      # The QL query compiled to no clause at all (a bad field / numeric / regex), or the
      # search itself failed. The empty filter matches EVERY flow, so running it would
      # replay the whole history — the opposite of what was asked. `detail` = the query,
      # or the underlying error for a failed search.
      BadQuery
      # The resolved identity set cannot produce a comparison: fewer than two identities
      # once the as-captured baseline is in place, so every trial would be the baseline
      # judged against itself and the run would report `no identity matched the baseline`
      # about a test that compared nothing. `detail` = where the set came from ("json" /
      # "project"), for a surface that wants to name the file or the tab to fix.
      NoIdentities
      # Two identities in the resolved set share a name (case-insensitively). Refused rather
      # than run, because the name is the ONLY thing that tells the rows of the results table
      # apart: two "admin" rows leave no way to say which session produced which verdict, and
      # `bypasses[].identities` names a string a caller then cannot resolve back to a slot.
      # The TUI's identity form has always refused it; this is the same rule for a `--identities`
      # file, an MCP `identities` array, and a hand-edited settings row. `detail` = the name.
      DuplicateIdentity
      # Two or more identities in the resolved set carry `baseline: true`. Refused rather than
      # run, and refused rather than silently resolved: the baseline is the ONE response every
      # other row is judged against, and a set with two of them does not say which. Running it
      # anyway compared nothing — both rows came back `baseline`, no row was left to compare,
      # and the surfaces disagreed about the word for that (MCP said `enforced`). The MCP
      # schema has always promised "Exactly one may carry baseline:true"; this enforces it for
      # `--identities`, an MCP `identities` array and a hand-edited settings blob alike.
      # `detail` = the names, in order.
      MultipleBaselines
      # Flows were selected, and every one of them was skipped — unsafe method, incomplete,
      # answered by gori, no identity changes it, out of scope, duplicate, missing. `detail` = the
      # per-reason tally; `PlanError#skipped` carries the full per-flow list, because "a run
      # that sends nothing says so" (DESIGN.md §7, 2026-07-26) and a bare count cannot.
      NothingToSend
      # An object id test (`PlanOptions#object_test?`) the selection or the given ids cannot
      # make: more than one flow, a parameter the request does not have, fewer than two ids.
      # The message says which (`ObjectIds::Invalid`); a surface adds the option names.
      BadObjectTest
    end

    getter reason : Reason
    getter detail : String?
    # Every flow the selection reached and why it will not be replayed. Populated for
    # `NothingToSend`, empty for the rest. Carried on the error — rather than left to a
    # summary string — so the surface that refuses can still list what it looked at.
    getter skipped : Array(Skipped)

    def initialize(@reason : Reason, message : String, @detail : String? = nil,
                   @skipped : Array(Skipped) = [] of Skipped)
      super(message)
    end
  end

  # One flow the selection reached but the run will not replay. `reason` is a
  # `Passive.skip_reason` symbol (plus `:out_of_scope` / `:duplicate` / `:repeated` / `:missing`,
  # which the selection decides rather than the flow itself; a `:missing` row has no method or url),
  # so `Passive.reason_label` is the one place a sentence for it is written.
  struct Skipped
    getter flow_id : Int64
    getter method : String
    getter url : String
    getter reason : Symbol

    def initialize(@flow_id : Int64, @method : String, @url : String, @reason : Symbol)
    end

    def label : String
      Passive.reason_label(@reason)
    end
  end

  # A normalized, surface-independent description of ONE authorize run.
  #
  # Each surface's remaining job is to parse ITS OWN input format into this — an
  # `OptionParser` for `gori run authorize`, the JSON args hash for the MCP `authorize_*`
  # tools, view state for the TUI tab — and nothing else. Everything downstream of it
  # (resolving a selection to flows, loading the project's identities, the skip decisions,
  # the Layer-1 scope verdict, the engine and the send loop) belongs to `Plan.build`.
  struct PlanOptions
    # The project the selection and the saved identities are read from. Required: both
    # halves of "which requests, under which identities" live in the project, and the whole
    # point of this seam is that neither surface answers them for itself.
    property store : Store
    # Captured flows to replay, by id, in the order given. Deduped against each other and
    # against the query's rows (`:duplicate`).
    property flow_ids : Array(Int64)
    # A QL query over history, appended after `flow_ids`. Same grammar as `gori run history`
    # and the TUI's `/` bar — one grammar for all of them (`QL.parse`).
    property query : String?
    # How many rows the query may contribute. A cap and not a paging window: every row here
    # becomes `identities.size` real requests, so an uncapped query turns a browse into a
    # replay of the whole session.
    property limit : Int32
    # Explicit identities as JSON — the shape `SessionSlot.parse_json` already reads, so a
    # `--identities FILE`, an MCP `identities` array serialized back, and the project's own
    # stored blob are one format. Nil falls back to the project's saved set.
    property identities_json : String?
    # Replay flows whose method is not in `Passive::SAFE_METHODS`. OFF by default and never
    # implied: a replayed POST/PUT/PATCH/DELETE runs the side effect again, once per
    # identity, and a query can select hundreds of them. A surface turns it on where a human
    # named the request (`gori run authorize <flow-id> --unsafe-methods`), which is the same
    # split the TUI draws between its manual queue and passive replay.
    property? unsafe_methods : Bool
    # Verify upstream TLS certificates.
    property? verify : Bool
    # Per-send connect/read/write timeout.
    property timeout : Time::Span
    # The project's HOST OVERRIDES table (/etc/hosts-style: dial THIS address for that
    # hostname), threaded to `Engine.live` and from there to the dialer. Nil is a real answer
    # — a spec that never opens a socket has no table to give — but a surface that sends must
    # supply one, or the operator's routing table is silently ignored and every identity is
    # replayed against whatever DNS resolves, which is the defect this argument exists for.
    #
    # A SNAPSHOT here rather than a live object, because both callers of this seam are
    # headless one-shot runs (`gori run authorize`, the MCP `authorize_*` tools) and neither
    # outlives the edit it would need to observe. The TUI does not build a PlanOptions; it
    # calls `Engine.live` directly with the session's live instance.
    property overrides : Gori::HostOverrides?
    # The object id test (`ObjectIds`): where the id is (`ObjectIds.find`) and which identity
    # owns which one. Either makes the run that test, on exactly one flow.
    property object_param : String?
    property object_owners : Array({String, String})

    def object_test? : Bool
      !@object_param.nil? || !@object_owners.empty?
    end

    def initialize(@store : Store,
                   *,
                   @flow_ids : Array(Int64) = [] of Int64,
                   @query : String? = nil,
                   @limit : Int32 = Plan::DEFAULT_LIMIT,
                   @identities_json : String? = nil,
                   @unsafe_methods : Bool = false,
                   @verify : Bool = true,
                   @timeout : Time::Span = ACTIVE_TIMEOUT,
                   @overrides : Gori::HostOverrides? = nil,
                   @object_param : String? = nil,
                   @object_owners : Array({String, String}) = [] of {String, String})
    end
  end

  # A ready-to-run authorize job: THE only place an `Authorize::Engine` is built from
  # options, and the only place a selection becomes a list of `Store::FlowDetail`.
  #
  # The Authorize tool shipped with an engine and a TUI tab and no seam, which is exactly
  # the shape AGENTS.md §2 names: the CLI and MCP adapters would each have grown their own
  # copy of *resolve flows → load identities → decide what to skip → check scope → build
  # engine → loop*, and the copies drift (the sibling builders' headers list the drifts that
  # were already live when they were written). One builder makes those answers the same by
  # construction.
  #
  # `outbound` is an ARGUMENT, never built here: Layer-1 strictness differs per surface on
  # purpose (`Outbound.agent` / `.cli` / `.interactive`, DESIGN.md §7), and constructing one
  # in here would silently collapse that distinction into whichever policy was hard-coded.
  struct Plan
    # A query's default row cap. Deliberately small: the run's request count is
    # `rows × identities`, so the number that reads as "a page of history" is already a few
    # hundred requests on a target.
    DEFAULT_LIMIT = 50

    getter engine : Engine
    # Baseline first is the ENGINE's job (`order_baseline_first`), not this list's — this is
    # the resolved set in the order the operator wrote it, with `Identity.as_captured`
    # prepended when nothing claimed the baseline.
    getter identities : Array(Identity)
    # The flows that will actually be replayed, in selection order. Never empty: a selection
    # that resolves to nothing to send raises `NothingToSend` instead of returning a plan
    # that quietly does nothing (DESIGN.md §7 — "a run that sends nothing says so").
    getter targets : Array(Store::FlowDetail)
    # The flows the selection reached and will NOT replay, each with its reason. Reported by
    # the surface, never swallowed: "gori sent nothing" and "there was nothing there" are
    # different answers and an operator has to be able to tell them apart (P4).
    getter skipped : Array(Skipped)
    # How many rows the QUERY contributed, before any skip decision — the only number
    # `--limit` governs, and the only one that can say whether it bit. A surface warns when
    # this reaches the cap: matching flows past it were never looked at.
    #
    # Explicit ids are NOT in it. Counting the whole selection (targets + skipped) meant
    # `gori run authorize 2 3 4 -q 'path:/soft' -n 4` warned that a query which matched one row
    # had been capped at four — the operator raises `--limit` and nothing changes, because the
    # cap never applied to the ids they typed.
    getter query_rows : Int32
    # Set when this run is an object id test; `targets` is then the one flow it tests.
    getter object_test : ObjectIds::Test?

    # The identities an object id test leaves out for want of an id. Empty for any other run,
    # which replays under all of them.
    def left_out : Array(Identity)
      @object_test.try(&.left_out(@identities)) || [] of Identity
    end

    # How many requests this run will put on the wire if nothing stops it: each target's
    # baseline plus every identity that changes it. One that does not is recorded `NoEffect`
    # and never sent, so `targets × identities` over-counted. The baseline's second send, which
    # depends on the answers, is not in it. Once, here: MCP reads it per poll.
    getter total_sends : Int32

    # `targets × identities`, and the baseline once more per GET (`Round#settle`): what the run
    # could send if every identity changed every request and every answer needed the second look.
    # A request that a rate limit turned away and is sent again is not in it (`Patience`).
    # A safety cap is judged on this, not on `total_sends`, which is a plan-time prediction the
    # engine re-decides per send (a slot refreshed before the send can change what it carries).
    def send_bound : Int32
      if test = @object_test
        return test.runs(@identities).sum { |(_, ids)| ids.size }
      end
      @targets.size * @identities.size + @targets.count(&.row.method.compare("GET", case_insensitive: true).zero?)
    end

    def initialize(@engine : Engine, @identities : Array(Identity),
                   @targets : Array(Store::FlowDetail), @skipped : Array(Skipped),
                   @query_rows : Int32 = 0, @limit : Int32 = 0,
                   @object_test : ObjectIds::Test? = nil)
      test = @object_test
      @total_sends = @targets.sum do |d|
        test ? test.send_count(d, @identities) : 1 + Passive.changing_identity_count(d, @identities)
      end
    end

    # Did `--limit` cut the query's contribution short? True only when a query ran and filled
    # the cap exactly — there may or may not have been more, and "may have been" is the honest
    # warning. Nil query, or fewer rows than the cap, is a selection the operator saw whole.
    def query_capped?(limit : Int32 = @limit) : Bool
      Plan.query_capped?(limit, @query_rows)
    end

    def self.query_capped?(limit : Int32, query_rows : Int32) : Bool
      limit > 0 && query_rows >= limit
    end

    # Replay every target under every identity, yielding each finished `Target` in selection order.
    # Several flows are in flight at once (`Sweep`).
    # Returns the number of FLOWS replayed (each one is `identities.size` requests).
    #
    # THE send loop, here rather than once per surface: `stop` is polled between requests
    # AND handed to the engine so it is also polled between identities, and a request the
    # stop cut short yields NOTHING — a partial set of trials must not become a Target (see
    # `Engine#run`). A surface that re-implemented this loop is one `if target` away from
    # reporting "enforced" for identities it never sent.
    #
    # `on_error` is how ONE unreplayable flow stops being fatal to the whole selection. A
    # send failure is already a `Trial` with an error, but a few things RAISE before any send:
    # a stored h2 pseudo-header head (`FlowRequest::PseudoHeaderHead`) is the reachable one.
    # Escaping here killed the run at that flow — `gori run authorize` lost every remaining
    # flow AND its buffered `--format json` array, and an MCP job went `:error` with the
    # results it already had. The TUI survived it because its own loop rescues per request;
    # a headless run has no reason to be less robust than the tab. Absent an `on_error` the
    # raise still escapes, so a surface has to decide rather than inherit silence.
    def run(stop : Proc(Bool)? = nil,
            on_error : Proc(Store::FlowDetail, Exception, Nil)? = nil,
            & : Store::FlowDetail, Target ->) : Int32
      sent = 0
      halted = stop || -> { false }
      work = ->(detail : Store::FlowDetail, lane : Lane) {
        if test = @object_test
          ObjectIds.run(@engine, detail, test, @identities, stop)
        else
          @engine.run(detail, @identities, stop, lane: lane)
        end
      }
      alone = ->(detail : Store::FlowDetail) { Sweep.alone?(detail, @identities) }
      Sweep.run(@engine, @targets, halted, alone, work) do |detail, answer|
        case answer
        in Target
          sent += 1
          yield detail, answer
        in Exception
          raise answer unless handler = on_error
          handler.call(detail, answer)
        in Nil
        end
      end
      sent
    end

    # "Neither a flow id nor a query" — the ONE argv-only refusal in this builder, split out
    # so a surface can ask it before it has a store, or a pipe, to ask it with. `resolve_flows`
    # is still its only raiser; nothing re-derives the condition next to a caller.
    #
    # `gori run authorize --identities -` used to drain the operator's identity generator,
    # resolve the project and open the store before reporting a mistake that was complete the
    # moment the arguments were typed (#1034). The surface now asks HERE first and formats the
    # answer through the same `PlanError::Reason` arm it always did, so the sentence, the
    # flags it names and the exhaustive `case` stay in one place.
    def self.no_selection?(flow_ids : Array(Int64), query : String?) : Bool
      flow_ids.empty? && query.try(&.strip).presence.nil?
    end

    def self.no_target_error : PlanError
      PlanError.new(PlanError::Reason::NoTarget, "no flows selected")
    end

    def self.build(options : PlanOptions, outbound : Gori::Outbound) : Plan
      # Selection FIRST, identities second. `partition` needs both, but only this order
      # reports the right mistake: a bare `gori run authorize` in a project with no saved
      # identities is a `NoTarget` ("name a flow id or --query"), and resolving identities
      # first answered it with `NoIdentities` — sending the operator off to configure a
      # tab when they had simply named nothing to replay.
      details, query_rows, missing = resolve_flows(options)
      identities = resolve_identities(options)
      test = options.object_test? ? object_test(options, details, identities) : nil
      targets, skipped = if test
                           partition_object_test(details.first, test, identities, outbound)
                         else
                           partition(details, identities, options, outbound)
                         end
      skipped = missing + skipped
      if targets.empty?
        detail = skip_tally(skipped)
        # The cap took these rows, so matching flows past it were never looked at — and one
        # of those may have been sendable. Said in the detail, so every surface carries it.
        if query_capped?(options.limit, query_rows)
          detail += "; the query was capped at #{options.limit} rows (`limit`/`--limit`), so " \
                    "matching flows past that were not looked at — raise it to include them"
        end
        raise PlanError.new(PlanError::Reason::NothingToSend,
          "every selected flow was skipped", detail, skipped)
      end
      new(engine: Engine.live(outbound, options.verify?, options.timeout, overrides: options.overrides),
        identities: identities, targets: targets, skipped: skipped, query_rows: query_rows,
        limit: options.limit, object_test: test)
    end

    # The object id test these options describe, or `BadObjectTest`. One flow by id: the ids
    # belong to one endpoint, and a query's rows are not one.
    private def self.object_test(options : PlanOptions, details : Array(Store::FlowDetail),
                                 identities : Array(Identity)) : ObjectIds::Test
      if options.query.try(&.strip).presence || options.flow_ids.uniq.size != 1
        raise ObjectIds::Invalid.new("an object id test takes exactly one flow id, and no query")
      end
      positions = ObjectIds.positions(ObjectIds.request_target(details.first))
      unless spec = options.object_param
        have = positions.map { |p| "#{p.spec} (#{p.value})" }.join(", ")
        raise ObjectIds::Invalid.new("nothing says which part of the request holds the id; it has #{have.presence || "none that could"}")
      end
      ObjectIds::Test.build(ObjectIds.find(positions, spec), options.object_owners, identities)
    rescue ex : ObjectIds::Invalid | Repeater::FlowRequest::PseudoHeaderHead
      raise PlanError.new(PlanError::Reason::BadObjectTest, ex.message || "bad object id test")
    end

    # `partition` for the one flow of an object id test. Layer 1 judges every URL the test
    # sends, not the captured one: a scope rule can hold one user's object and not another's.
    private def self.partition_object_test(detail : Store::FlowDetail, test : ObjectIds::Test,
                                           identities : Array(Identity),
                                           outbound : Gori::Outbound) : {Array(Store::FlowDetail), Array(Skipped)}
      row = detail.row
      if reason = ObjectIds.skip_reason(detail, test, identities)
        return {[] of Store::FlowDetail, [Skipped.new(row.id, row.method, row.url, reason)]}
      end
      if refused = test.targets(detail).find { |t| outbound.check_request(row.scheme, row.host, t, row.port).blocked? }
        url = Store::FlowRow.url_of(row.scheme, row.host, row.port, refused)
        return {[] of Store::FlowDetail, [Skipped.new(row.id, row.method, url, :out_of_scope)]}
      end
      {[detail], [] of Skipped}
    end

    # The identity set the run replays under: the explicit JSON when the surface has one,
    # else the project's saved set — the SAME blob the TUI's identities pane writes
    # (`Store::AUTHORIZE_IDENTITIES_KEY`), so `gori run authorize` and `authorize_start`
    # default to the identities the operator already configured in the tab.
    #
    # `Identity.as_captured` is prepended whenever nothing claims the baseline. Without it
    # `Engine#order_baseline_first` would promote the operator's FIRST identity to baseline
    # and judge it against itself, so a single supplied identity — the ordinary CLI shape,
    # `--identity '{"name":"anon","remove":["Cookie"]}'` — would compare nothing.
    private def self.resolve_identities(options : PlanOptions) : Array(Identity)
      source = options.identities_json ? "json" : "project"
      raw = options.identities_json ||
            options.store.setting(Store::AUTHORIZE_IDENTITIES_KEY)
      # A malformed blob degrades to an empty list rather than raising — see
      # `SessionSlot.parse_json`. That is right on the project-open path and wrong here, so
      # the emptiness is what gets named, with `detail` saying which source produced it.
      list = SessionSlot.parse_json(raw)
      reject_duplicate_names(list)
      reject_multiple_baselines(list)
      list = SessionSlot.with_captured_baseline(list)
      if list.size < 2
        raise PlanError.new(PlanError::Reason::NoIdentities,
          "need at least one identity besides the baseline to compare against", source)
      end
      list
    end

    # Refuse a set whose rows cannot be told apart. Case-insensitive, matching the TUI form's
    # own check — `$Session` and `$SESSION` are two binding names everywhere in gori, but two
    # IDENTITIES called `admin` and `Admin` are two rows a person reads as one.
    private def self.reject_duplicate_names(list : Array(Identity)) : Nil
      seen = Set(String).new
      list.each do |id|
        next if seen.add?(id.name.downcase)
        raise PlanError.new(PlanError::Reason::DuplicateIdentity,
          "two identities are called #{id.name.inspect}", id.name)
      end
    end

    # Refuse a set with more than one baseline. Counted over the WHOLE list rather than
    # stopping at the first flag, so the message can name both — the operator's next action is
    # to clear one, and they need to know which two are competing.
    #
    # This is the same shape as `reject_duplicate_names` and for the same reason: the run below
    # would not fail, it would succeed while comparing nothing. Every non-baseline trial is
    # judged against the baseline, so a second baseline row removes itself from the comparison
    # set; two identities both flagged left `Target#trials` with no comparison in it at all,
    # and a headline built out of "no identity matched the baseline" reported that as
    # `enforced`.
    private def self.reject_multiple_baselines(list : Array(Identity)) : Nil
      claimed = list.select(&.baseline?)
      return if claimed.size < 2
      names = claimed.map(&.name.inspect).join(", ")
      raise PlanError.new(PlanError::Reason::MultipleBaselines,
        "#{claimed.size} identities claim the baseline (#{names})", names)
    end

    # The selection, resolved to flows in the order the operator expressed it: explicit ids
    # first, then the query's rows (newest first, as every other QL listing reads).
    # Duplicates survive as rows here and are counted as `:duplicate` skips by `partition` —
    # dropping them silently would make `--flow 7 --flow 7` and `--flow 7` look identical
    # while one of them asked for something impossible.
    #
    # Returns the flows, how many rows the query contributed — the count `--limit` caps, and
    # the only one a "capped" warning may be built from (see `Plan#query_capped?`) — and the
    # explicit ids that name no flow.
    private def self.resolve_flows(options : PlanOptions) : {Array(Store::FlowDetail), Int32, Array(Skipped)}
      query = options.query.try(&.strip).presence
      raise no_target_error if no_selection?(options.flow_ids, query)
      details = [] of Store::FlowDetail
      missing = [] of Skipped
      # A pruned/unknown id contributes no flow rather than raising: it is not a flow that
      # was declined, it is a flow that no longer exists, and `NoFlows` below is what fires
      # when that leaves the selection empty. It is still NAMED as a `:missing` skip, the way
      # a duplicate is, or a typo'd id would make the run look complete (#1684).
      options.flow_ids.each do |id|
        if d = options.store.get_flow(id)
          details << Round.lean(d)
        else
          missing << Skipped.new(id, "", "", :missing)
        end
      end
      query_rows = 0
      query.try do |q|
        rows = search(options, q)
        # The SEARCH's row count, not the flows it resolved to: `--limit` is applied by the
        # search, so a row whose flow has since been pruned still used up one of the cap's
        # slots and still means the query may have had more to give.
        query_rows = rows.size
        rows.each { |row| options.store.get_flow(row.id).try { |d| details << Round.lean(d) } }
      end
      if details.empty?
        raise PlanError.new(PlanError::Reason::NoFlows, "no captured flows matched the selection", query)
      end
      {details, query_rows, missing}
    end

    # The query's rows. Mirrors `gori run history`'s reading of a QL query exactly, because
    # they are the same grammar and an operator who narrowed a listing expects the same rows
    # to be the ones replayed:
    #
    #   * a query that compiles to NO clause is refused, not run. `QL::EMPTY` matches every
    #     flow, so a typo (`status:>=foo`) would replay the entire history under every
    #     identity — the widest possible reading of the narrowest possible intent.
    #   * `index_pending!` first for an FTS query. Trigram indexing is off-commit (Store V4),
    #     so a `body:` query run right after a capture would silently see fewer rows — and a
    #     drain that did not FINISH is refused, not run (see below).
    #   * `raise_on_error: true`. `search` otherwise degrades a failed query to no matches,
    #     which here is indistinguishable from "nothing matched" — and the two need opposite
    #     responses.
    private def self.search(options : PlanOptions, query : String) : Array(Store::FlowRow)
      # A `scope:` term needs the project's rules; `Authorize` always has a project in play, so
      # the lens is always available (see `PlanOptions#store`).
      lens = Scope.ql_lens(options.store)
      # …and when that project has NO scope rules, a scope question is refused rather than run.
      # This is `gori run history delete`'s guard, on the surface with the other kind of teeth:
      # `scope:in` compiles to a never-match and would select nothing, but `-scope:in` is that
      # never-match NEGATED — every flow — and it clears `reject_empty?` below, which compares
      # the compiled SQL against `1` and not against `NOT (0)`. Every selected row here becomes
      # `identities.size` real requests against a live target.
      if QL.uses_scope?(query) && !lens.configured?
        raise PlanError.new(PlanError::Reason::BadQuery,
          "query #{query.inspect} asks about scope, but this project has NO scope rules — nothing " \
          "is in scope, so a scope term selects nothing and a NEGATED one selects EVERY flow", query)
      end
      filter = QL.parse(query, scope: lens)
      if QL.reject_empty?(query, filter)
        raise PlanError.new(PlanError::Reason::BadQuery,
          "query #{query.inspect} did not match any field", query)
      end
      # A term QL cannot use is DROPPED, which widens the selection — and every extra row is
      # `identities.size` real requests. History only warns about that; a replay refuses it.
      dropped = QL.analyze(query, scope: lens).ignored
      unless dropped.empty?
        raise PlanError.new(PlanError::Reason::BadQuery,
          "query #{query.inspect} has terms QL cannot use (#{dropped.join(", ")}); dropping them " \
          "would select MORE flows than asked", query)
      end
      if filter.uses_fts?
        # `drain_fts!`, not `index_pending!`: that one reports a batch that lost SQLite's single
        # writer slot to a capturing peer as "0 indexed" and returns there, rows still dirty, so
        # its return says nothing about whether the index caught up — and it gives up on a
        # collision that is over milliseconds later. Replaying the short set anyway is the worst
        # silence on this surface: an access-control sweep that quietly skipped flows reports the
        # SAME "no bypasses found" as one that actually looked at them.
        #
        # A plain `Gori::Error`, deliberately not a `PlanError`. Every `PlanError::Reason` arm on
        # both surfaces (`cli/run/authorize.cr`, `mcp/tools/authorize.cr`) concatenates a tail to
        # the message it carries, and `BadQuery`'s — "a query that compiles to no clause matches
        # EVERY captured flow" — would contradict this sentence for an operator reading it. The
        # CLI's top-level `rescue ex : Error` (cli.cr) prints this verbatim; MCP's `call` returns
        # it verbatim too.
        if (pending = options.store.drain_fts!) > 0
          raise Gori::Error.new("#{Gori.plural(pending, "flow")} could not be indexed for " \
                                "free-text search (this project's writer is busy — another gori is " \
                                "capturing it), so #{query.inspect} cannot see all of them and this " \
                                "run would replay fewer flows than asked while reporting a clean " \
                                "sweep. Nothing was sent; retry in a moment.")
        end
      end
      begin
        options.store.search(filter, options.limit, raise_on_error: true)
      rescue ex
        raise PlanError.new(PlanError::Reason::BadQuery,
          "query #{query.inspect} failed: #{ex.message}", ex.message)
      end
    end

    # Split the selection into what will be replayed and what will not, NAMING every
    # refusal. The order of the tests is the TUI's (`AuthorizeController#accept_seed`): the
    # flow's own disqualifications first, then scope, then the duplicate check — so a flow
    # that is both incomplete and out of scope reports the same reason on every surface.
    private def self.partition(details : Array(Store::FlowDetail),
                               identities : Array(Identity),
                               options : PlanOptions,
                               outbound : Gori::Outbound) : {Array(Store::FlowDetail), Array(Skipped)}
      targets = [] of Store::FlowDetail
      skipped = [] of Skipped
      seen = Set(Int64).new
      asked = Set(Question).new
      details.each do |detail|
        row = detail.row
        if reason = skip_reason(detail, identities, options)
          skipped << Skipped.new(row.id, row.method, row.url, reason)
          next
        end
        # LAYER 1, judged on the DIAL target. `check_request` runs the scheme/host the engine
        # will actually connect to through `Outbound.scope_url`, which reduces an
        # absolute-form request line (what the capture proxy stores) to its path and rebuilds
        # it against the dial host — so a Host-header/SSRF capture cannot authorise itself
        # against the spoofed host's rules. Layer 2 (Sandbox + EXCLUDE) still applies per
        # send inside `Fuzz::Sender`, and `Target#blocked` is how a run reports it.
        #
        # WHICH gate this is remains the surface's decision, which is why `outbound` is an
        # argument: `Outbound.cli` leaves an unconfigured project permissive, `Outbound.agent`
        # refuses it, and the TUI's passive path picks the strictest `Outbound.allowlist` of
        # its own accord.
        if outbound.check_request(row.scheme, row.host, row.target, row.port).blocked?
          skipped << Skipped.new(row.id, row.method, row.url, :out_of_scope)
          next
        end
        # By FLOW ID, not by endpoint: this is the manual selection, where naming the same
        # capture twice is an accident. Passive replay keys on the endpoint instead, and for
        # its own reason — see `Passive.key`.
        unless seen.add?(row.id)
          skipped << Skipped.new(row.id, row.method, row.url, :duplicate)
          next
        end
        # A poll or a page opened ten times is one question. Only for the query's rows, whose newest
        # copy comes first: a flow named by id is replayed.
        if !asked.add?(question(detail)) && !options.flow_ids.includes?(row.id)
          skipped << Skipped.new(row.id, row.method, row.url, :repeated)
          next
        end
        targets << detail
      end
      {targets, skipped}
    end

    # What a flow asks: its URL, the status it was answered with, and the bytes it is replayed with.
    # Its session is in those, so one endpoint captured as two users is two questions. The status
    # keeps a page that was served beside a later capture that was not.
    private alias Question = {String, String?, Int32?, Bytes, Bytes?}

    private def self.question(detail : Store::FlowDetail) : Question
      row = detail.row
      told = ["Referer"]
      told.concat(CONDITIONAL_HEADERS) if Passive::SAFE_METHODS.includes?(row.method.upcase)
      head = SessionSlot.overlay_head(detail.request_head, Identity.new("", remove_headers: told))
      {row.url, Repeater::FlowRequest.captured_sni(detail), row.status, head, detail.request_body}
    end

    # `Passive.skip_reason`, with the unsafe-method refusal lifted when the surface asked for
    # it. One implementation of "can this flow be replayed at all" rather than a second copy
    # of the rules here: `:incomplete`, `:short_circuited` and `:no_effect` are properties of
    # the flow and the identity set, and they hold whoever is asking. The lifted form lives in
    # `Passive.manual_skip_reason` — the TUI's manual queue asks the same question and has to
    # get the same answer, or one surface refuses a flow another one replays.
    #
    # A row only the QUERY brought in is also asked `Passive.nothing_private?`: nobody chose that
    # stylesheet. One named by id is replayed.
    private def self.skip_reason(detail : Store::FlowDetail, identities : Array(Identity),
                                 options : PlanOptions) : Symbol?
      reason = if options.unsafe_methods?
                 Passive.manual_skip_reason(detail, identities)
               else
                 Passive.skip_reason(detail, identities)
               end
      return reason if reason || options.flow_ids.includes?(detail.row.id)
      :nothing_private if Passive.nothing_private?(detail)
    end

    # The per-reason tally: the `NothingToSend` detail AND the report of a partial run,
    # one implementation so the refusal and the report of a partial run agree.
    def self.skip_tally(skipped : Array(Skipped)) : String
      counts = Hash(Symbol, Int32).new(0)
      skipped.each { |s| counts[s.reason] += 1 }
      counts.map { |(reason, n)| "#{n} #{Passive.reason_label(reason)}" }.join(" · ")
    end
  end
end
