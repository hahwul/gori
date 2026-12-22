require "./env"
require "./session_slot"
require "./store"

module Gori
  # The project's session slots, plus WHICH ONE is active.
  #
  # A slot is a named send context: a header overlay plus a namespace for the values
  # `Bindings` observes (see `SessionSlot`). This class owns the persisted list — one settings
  # row, the same one the Authorize tab has always written — and the ACTIVE pointer, which is
  # the only piece of session state a send seam has to consult.
  #
  # ## Why the active slot is in memory and the list is on disk
  #
  # The list is configuration: header names, header values an operator typed, and which
  # extract rules belong to which identity. Configuration persists, exactly as `env.vars` and
  # the Rewriter's rules do.
  #
  # The active pointer does NOT, and it is the same argument `Bindings` makes about a value:
  # a slot with nothing bound in it is a slot that resolves nothing, and every binding table
  # is empty at process start by design. Restoring "admin is active" into an empty admin
  # table would hand the next send an overlay whose `$SESSION` is literal — a 401 the operator
  # did not ask for and cannot see the cause of. Activation is one keystroke and one line of
  # `gori run`; a stale one is a support ticket.
  #
  # ## What is NOT here
  #
  # No cookie jar. A slot carries the headers the operator wrote and the bindings gori
  # observed; it does not parse `Set-Cookie`, keep a path/domain tree, or expire anything.
  # RFC 6265 storage is a separate feature with its own failure modes, and the case operators
  # actually ask for — "send these headers as this identity" — is this one.
  #
  # No hidden auto-login. `--bind-from` replays ONE named flow to fill a binding table, and a
  # slot's REFRESH (#1233, `SessionRefresh`) replays the Repeater sessions the operator put in
  # its list — manually, or before a send when the operator set a `refresh_before` policy on the
  # slot. Both run only what the operator named, and a refresh is recorded in History and the
  # event log. What gori still never does is decide by itself that a response means "log in
  # again" (retry-after-401): that reinterprets an answer, and in Authorize the 401 IS the
  # answer (DESIGN.md §7 2026-09-25).
  class SessionSlots
    # The settings key. Deliberately the SAME row Authorize identities have always used:
    # identities are slots, so an existing project's identities ARE its slots and a new key
    # would silently orphan every one of them on upgrade.
    KEY = Store::SESSION_SLOTS_KEY

    def initialize(@store : Store, slots : Array(SessionSlot), @raw : String? = nil)
      @mutex = Mutex.new
      @slots = slots
      @active = nil.as(String?)
      @rev = 0_u64
      # Lock-free fast path for the send seams: with no slot claiming a rule, `Bindings`
      # skips every namespacing test and behaves exactly as it did before slots existed.
      # Same pattern and the same reason as `Bindings`' own `@enabled_count`.
      @scoped_count = Atomic(Int32).new(count_scoped(slots))
      # The same lock-free fast path for the before-send refresh check (#1233): a project with
      # no slot carrying an automatic refresh policy pays one atomic read per send and nothing
      # else — `Fuzz::Sender#send` asks on every request of a sweep.
      @auto_count = Atomic(Int32).new(count_auto(slots))
      # Set by `Bindings` (a `Proc`, not a typed reference: core's dependency runs
      # bindings → session_slots and must not run back). Fired with the SURVIVING slot names
      # after every list write so a per-slot binding table whose slot is gone can be dropped —
      # a name is the only key `Bindings` has, so a new slot reusing a deleted one's name
      # would otherwise resolve the deleted identity's live credential. `nil` is the stronger
      # signal "no name can be vouched for" — see `reload`.
      @on_slots_changed = nil.as(Proc(Array(String)?, Nil)?)
    end

    # Called by `Bindings#initialize`. One proc, replaced rather than accumulated: a second
    # `Bindings` over the same registry supersedes the first.
    def on_slots_changed=(cb : Proc(Array(String)?, Nil)?)
      @on_slots_changed = cb
    end

    def self.load(store : Store) : SessionSlots
      # The raw blob travels with the parsed list: `reload` compares it to decide whether the
      # persisted row moved at all, and a re-serialization of the parsed list is not the same
      # string (an older or hand-written blob round-trips through `parse_json` lossily).
      raw = store.setting(KEY)
      new(store, SessionSlot.parse_json(raw), raw)
    end

    def slots : Array(SessionSlot)
      @mutex.synchronize { @slots.dup }
    end

    def find(name : String) : SessionSlot?
      @mutex.synchronize { @slots.find(&.name.==(name)) }
    end

    # The slot holding the Authorize baseline, or nil with no slots.
    def baseline_name : String?
      @mutex.synchronize { @slots.find(&.baseline?).try(&.name) }
    end

    # The line a writing surface says when a create, edit or delete moved the baseline as a
    # side effect (`with_one_baseline`), or nil when it stayed put. `before` is the baseline's
    # name before the write, already following a rename of that same slot.
    def self.baseline_moved_note(before : String?, after : String?) : String?
      return nil if before == after
      return "no slot holds the Authorize baseline any more — runs compare with the request as captured" unless after
      "the Authorize baseline is now #{after.inspect}#{before ? " (was #{before.inspect})" : ""} — " \
      "every other slot's response is judged against it"
    end

    # The line a writing surface says when `slot` claims a rule name no extract rule in this
    # project carries, or nil. Said, not refused, as `Env.slot_env_warning` is: the rule may be
    # created next. Until then the claim does nothing, and a typo'd name never would.
    def unknown_rules_note(slot : SessionSlot) : String?
      return nil if slot.rules.empty?
      known = @store.extract_rules.map(&.name)
      missing = slot.rules.reject { |n| known.includes?(n) }
      return nil if missing.empty?
      one = missing.size == 1
      "#{missing.map(&.inspect).join(", ")} #{one ? "is not an extract rule" : "are not extract rules"} in " \
      "this project, so the slot claims nothing under #{one ? "that name" : "those names"} until one is created"
    end

    # The slot already holding `name` CASE-INSENSITIVELY, ignoring `except` (the row a rename
    # is moving), or nil when the name is free. The WRITE side's question, and a different one
    # from `find`.
    #
    # `find` is exact and must stay exact: `activate`, `--slot NAME` and `Bindings`' per-slot
    # tables are all keyed by the literal string. But two slots called `admin` and `Admin` are
    # two rows a person reads as one, so `Authorize::Plan.reject_duplicate_names` refuses the
    # whole set (`PlanError::DuplicateIdentity`) and the TUI's identity form has always
    # rejected the second one. The CLI and MCP writers asked `find`, so they created the pair
    # happily — and from then on EVERY Authorize run in that project aborted, on all three
    # surfaces, until an operator noticed and renamed one by hand. The rule lives here for the
    # same reason the single-baseline rule does: three copies of it is how the surfaces came
    # to disagree.
    #
    # Returns the EXISTING spelling so a refusal can name it — "a slot called \"Admin\" already
    # exists" is baffling next to a list that shows `admin`.
    def name_clash(name : String, except : String? = nil) : String?
      needle = name.downcase
      skip = except.try(&.downcase)
      @mutex.synchronize do
        @slots.find { |s| (d = s.name.downcase) == needle && d != skip }.try(&.name)
      end
    end

    # Bumped on every list edit and every activation. `Bindings` folds this into its own `rev`
    # so a consumer caching a merged snapshot (`Rules`, on the proxy hot path) repaints when
    # the send context changes and not only when a value does.
    def rev : UInt64
      @rev
    end

    # Replace the whole list. Returns false when the write did NOT commit (store busy, locked
    # or closing) — `Bindings#remove`'s contract, for the same reason: a surface that reports
    # having saved a slot the operator will not find after a restart is worse than one that
    # says the project was busy.
    #
    # The ACTIVE pointer follows the list: a slot that is no longer there cannot be the send
    # context, and leaving a dangling name would make `overlay` a silent no-op that the
    # readout still reports as active.
    def save(list : Array(SessionSlot)) : Bool
      list = respell(list)
      blob = SessionSlot.serialize(list)
      return false unless @store.set_setting(KEY, blob)
      install(list, blob)
      true
    end

    # Header VALUES re-spelled into the grammar the DATABASE is marked with, when this process
    # speaks a different one — see `store/env_write_guard.cr`. A slot header value is
    # `EnvMigration::Kind::Slot`: `Env.expand_bindings_as` is the only pass over it and it resolves
    # BIND alone, so an env-var name there was never a reference and stays literal text.
    #
    # The slot NAME and its claimed rule names are table keys, not tokens, and are left alone.
    private def respell(list : Array(SessionSlot),
                        w : Store::EnvWrite? = @store.env_write) : Array(SessionSlot)
      return list unless w
      list.map do |slot|
        headers = slot.set_headers.map do |(name, value)|
          slot.literal_header?(name) ? {name, value} : {name, w.call(value, EnvMigration::Kind::Slot)}
        end
        slot.copy_with(set_headers: headers)
      end
    end

    # Publish a list this process has just committed. Split out of `save` so the
    # TRANSACTIONAL edits below reach the same in-memory bookkeeping by the same door.
    #
    # `rename` ({old, new}) carries the active pointer across a rename (`update`): the slot is
    # still there under its new name, so the send context must not silently fall back to
    # as-captured.
    private def install(list : Array(SessionSlot), blob : String, rename : {String, String}? = nil) : Nil
      @mutex.synchronize do
        @slots = list
        @active = rename[1] if rename && @active == rename[0]
        # This process's own write is not an external edit: remembering the bytes it committed
        # is what keeps the next `reload` from reading them back as somebody else's rotation
        # and pruning the tables this list's slots just bound into.
        @raw = blob
        @active = nil unless (a = @active) && list.any?(&.name.==(a))
        @rev &+= 1
      end
      @scoped_count.set(count_scoped(list))
      @auto_count.set(count_auto(list))
      # OUTSIDE the synchronize block, in the same position `bump_highlight_rev` holds: the
      # callback takes `Bindings`' mutex, and bindings.cr's `values` states the two must never
      # nest. Keyed on the NAME SET, never on object identity — `with_one_baseline` rebuilds
      # every element, so a baseline move must prune nothing.
      @on_slots_changed.try &.call(list.map(&.name))
      Env.bump_highlight_rev
    end

    # Read-modify-write the persisted list with the READ taken INSIDE the store's write
    # transaction (`Store#mutate_setting`).
    #
    # The list is ONE settings row holding the whole document, so `save` is an unconditional
    # overwrite of everything. Every ONE-slot edit below used to build its new list from
    # `slots` — this process's snapshot — and hand it to `save`, which meant `session add
    # user` in one process DELETED the `admin` a peer had added since we last read the row,
    # and reported success. Same shape, same measurement, and the same fix as the note set.
    #
    # `block` is handed the list as the transaction reads it and returns the list to persist,
    # or nil to write nothing (a deterministic "no such slot"). It runs on the WRITER FIBER —
    # so it must not take `@mutex`, which is why every caller below is a pure function of its
    # argument and `install` runs only after the commit.
    private def mutate(rename : {String, String}? = nil, &block : Array(SessionSlot) -> Array(SessionSlot)?) : Bool
      applied = nil.as(Array(SessionSlot)?)
      blob = nil.as(String?)
      # The re-speller is built HERE, outside the transaction: `env_write` reads three settings rows
      # and the extract rules, and the block below runs on the WRITER FIBER — a read issued from
      # there, inside the write it is serving, is the one thing that cannot happen. Applying it is
      # pure, so it goes inside.
      w = @store.env_write
      committed = @store.mutate_setting(KEY) do |raw|
        list = block.call(SessionSlot.parse_json(raw))
        if list
          list = respell(list, w)
          applied = list
          blob = SessionSlot.serialize(list)
        end
      end
      return false unless committed
      list = applied
      written = blob
      return false unless list && written
      install(list, written, rename)
      true
    end

    # Re-read the persisted list (an MCP / other-instance edit), keeping the active pointer
    # when the slot it names survived. Same shape as `Bindings#reload`.
    #
    # Keyed on the persisted BLOB, and both halves of that are load-bearing.
    #
    # A row this process last read or wrote itself is not an edit: returning early is what lets
    # the TUI's `data_version` tick (`Runner#apply_external_change`) call this on every commit
    # — own captures included — without moving `@rev`, which `Bindings#rev` folds and
    # `Rules#subst_snapshot` memoises against on the proxy path. The neighbouring reloads in
    # that method make the same bargain (`Env.load_project` publishes only on a real delta,
    # `colormarker.reload` bails on an unchanged rule set).
    #
    # A row that DID move drops EVERY per-slot table, not the ones whose name is gone: a peer's
    # `session remove admin` and `session add admin` are two writes and this process sees only
    # the row they land on, so `admin` is present on both sides of a write that discarded the
    # identity — the surviving-name key `save` can use (it fires mid-delete, with the list the
    # delete produced) says "nothing to prune" about the exact case the prune exists for. There
    # is no persisted slot id to tell one `admin` from the next, so no name can be vouched for.
    # The cost of over-pruning is a `$SESSION` that resolves to nothing — the failure this
    # class's doc already chose ("a slot with nothing bound in it is a slot that resolves
    # nothing"); the cost of under-pruning is a discarded identity's live credential going out
    # in an authorization test.
    #
    # The row is the ONLY signal here, and that bounds what this catches: a re-add whose
    # persisted definition is byte-identical to what this process last read is indistinguishable
    # from no write at all. Closing that would need a persisted per-slot id, which the blob
    # deliberately does not carry (an old build has to read it — see `SessionSlot.serialize`).
    # In-process the identical case IS caught, because `save` fires mid-delete with the list the
    # delete produced (spec/bindings_slots_spec.cr).
    #
    # ONE narrowing, and it is about what a row can carry rather than about trust: a write that
    # moved only the REFRESH half of the list (#1233 — a step appended, a policy changed, or
    # `Store#delete_repeater` detaching a step whose tab was closed) left every identity
    # exactly as it was, so it prunes nothing. Without it, closing any Repeater tab a slot
    # named as a refresh step wiped every slot's live token in every process watching the
    # project. `SessionSlot#same_identity?` is the comparison, in list order.
    def reload : Nil
      raw = @store.setting(KEY)
      return if raw == @raw
      fresh = SessionSlot.parse_json(raw)
      identity_moved = true
      @mutex.synchronize do
        identity_moved = !same_identities?(@slots, fresh)
        @raw = raw
        @slots = fresh
        @active = nil unless (a = @active) && fresh.any?(&.name.==(a))
        @rev &+= 1
      end
      @scoped_count.set(count_scoped(fresh))
      @auto_count.set(count_auto(fresh))
      # nil, not the surviving names — see above. The MCP path reloads before every write
      # (`fresh_slots`), and the TUI's on every tick, so this is where an out-of-process
      # rotation is caught at all.
      @on_slots_changed.try &.call(nil) if identity_moved
      Env.bump_highlight_rev
    end

    private def same_identities?(a : Array(SessionSlot), b : Array(SessionSlot)) : Bool
      a.size == b.size && a.zip(b).all? { |(x, y)| x.same_identity?(y) }
    end

    # ── list edits ────────────────────────────────────────────────────────────
    #
    # `save` takes a whole list, which is what the TUI's identities card hands it (the card
    # holds the array and edits it in place). A surface that names ONE slot — `gori run
    # session add`, MCP `create_session_slot` — would otherwise each rebuild the list and each
    # re-decide what "exactly one baseline" means, and three copies of that rule is how the
    # Authorize tab and a headless run come to disagree about which slot a run is judged
    # against. So the rule lives here, once.
    #
    # All four return `save`'s answer: false means the project was NOT written. They do NOT
    # answer "no such slot" / "that name is taken" — a caller that needs to tell those apart
    # from a busy store asks `find` first, the same split `HostOverrides` makes for the same
    # reason (a deterministic refusal reported as retryable makes an agent loop).

    # Append a slot. The caller has already established the name is free.
    #
    # IDEMPOTENT ON THE NAME, and that is the one thing the transaction added: the list the
    # write amends is the persisted one, so a peer may have created a slot under this name
    # between the caller's `find` and this write. Two rows with one name would break the key
    # this whole class is built on (`find`, `activate`, and `Bindings`' per-slot tables are
    # all keyed by NAME and nothing else), so the caller's definition REPLACES that row in
    # place instead. Only the peer's same-named slot is lost — never the rest of their list,
    # which is what an unconditional `save` of our snapshot used to erase.
    def add(slot : SessionSlot) : Bool
      mutate do |list|
        idx = list.index(&.name.==(slot.name))
        idx ? (list[idx] = slot) : (list << slot)
        with_one_baseline(list, slot.baseline? ? slot.name : nil)
      end
    end

    # Replace the slot named `name`, IN PLACE — the list order is the order the Authorize tab
    # replays in, so an edit must not move a row. A rename is an ordinary update: `replacement`
    # carries the new name and the caller has checked it is free.
    def update(name : String, replacement : SessionSlot) : Bool
      mutate({name, replacement.name}) do |list|
        idx = list.index(&.name.==(name))
        if idx
          list[idx] = replacement
          # An update that TOOK the baseline clears it everywhere else; one that dropped it
          # leaves the set to the as-captured request.
          with_one_baseline(list, replacement.baseline? ? replacement.name : nil)
        end
      end
    end

    # Drop the slot named `name`. Unlike the TUI card this does NOT refuse the last one: an
    # Authorize run needs two, but a project with zero slots is exactly the pre-slot project
    # every playbook assumes, and a CLI that cannot undo its own `add` is worse.
    def remove(name : String) : Bool
      mutate do |list|
        before = list.size
        list.reject!(&.name.==(name))
        with_one_baseline(list, nil) unless list.size == before
      end
    end

    # Move the baseline — the flag every other slot is judged against. Separate from `update`
    # because it is the one edit that changes TWO rows.
    def set_baseline(name : String) : Bool
      mutate do |list|
        with_one_baseline(list, name) if list.any?(&.name.==(name))
      end
    end

    # At most one baseline, enforced by construction rather than by every caller remembering
    # to clear the old one — "at most": `winner` names the slot that must hold it, and nil keeps
    # whichever slot already does. When none does, none is promoted: `Authorize::Plan` and the
    # Authorize tab then anchor the run on the request AS CAPTURED
    # (`SessionSlot.with_captured_baseline`). The first row used to inherit the flag, so a
    # project whose first saved slot was `bob` judged everyone against bob and never compared
    # bob with the session the flow was captured under — a real IDOR read `enforced`.
    private def with_one_baseline(list : Array(SessionSlot), winner : String?) : Array(SessionSlot)
      return list if list.empty?
      pick = winner || list.find(&.baseline?).try(&.name)
      list.map { |s| s.baseline? == (s.name == pick) ? s : s.with_baseline(s.name == pick) }
    end

    # ── the active slot ───────────────────────────────────────────────────────

    # The send context, or nil for "as captured" — no overlay, global bindings only. nil is
    # the DEFAULT and the baseline: with no slot active nothing here changes a byte, which is
    # what makes every playbook written before slots existed keep working.
    def active : SessionSlot?
      @mutex.synchronize { (a = @active) ? @slots.find(&.name.==(a)) : nil }
    end

    def active_name : String?
      @mutex.synchronize { @active }
    end

    # Select the send context. `nil` deactivates (back to as-captured). False when there is no
    # such slot — the caller reports it; silently leaving the previous slot active would make
    # a typo'd name send the wrong identity's credential.
    #
    # An as-captured slot (`passthrough?` with no rules) may be selected by name like any
    # other: it is the explicit way to say "this request's own session", and it reads better
    # in a readout than an empty pointer.
    def activate(name : String?) : Bool
      @mutex.synchronize do
        if name.nil?
          @active = nil
        else
          return false unless @slots.any?(&.name.==(name))
          @active = name
        end
        @rev &+= 1
      end
      Env.bump_highlight_rev
      true
    end

    # ── what `Bindings` asks ──────────────────────────────────────────────────

    # Is ANY slot claiming ANY extract rule? Read per response on the proxy path, so it is
    # lock-free: a project whose slots are pure header overlays (every Authorize identity ever
    # written before this change) pays nothing for the namespacing tests.
    def scoped? : Bool
      @scoped_count.get > 0
    end

    # Every rule name ANY slot claims. Taken as a whole SET rather than asked per rule,
    # because the caller (`Bindings#candidates`) is inside its own mutex on the proxy response
    # path: one snapshot outside both locks beats N calls that each take this one, and it
    # keeps the two mutexes from ever nesting. Guarded by `scoped?` so the common project —
    # no slot claims anything — never allocates it.
    def claimed_names : Set(String)
      @mutex.synchronize do
        set = Set(String).new
        @slots.each { |slot| slot.rules.each { |name| set << name } }
        set
      end
    end

    # Every slot name that could hold a binding table, for the masking half of `Bindings`.
    def names : Array(String)
      @mutex.synchronize { @slots.map(&.name) }
    end

    # ── the overlay ───────────────────────────────────────────────────────────

    # The active slot's header overlay, applied to final wire bytes at a send seam. Returns
    # the same slice when there is nothing to do — the common case, and byte-fidelity (P7)
    # besides.
    #
    # `resolve` expands a `$NAME` the operator wrote into a slot header VALUE, against
    # whatever the caller resolves against (`Bindings` hands it `Env.expand_bindings` with the
    # boundary guard ON, because a resolved value is the ORIGIN'S bytes and a CR/LF in a
    # header forges a message boundary — see `Bindings.boundary_forging?`). Header NAMES are
    # never scanned.
    #
    # HEADER-ONLY, always: `SessionSlot.overlay_wire` splits the message and touches header
    # lines alone, so the body is byte-exact and Content-Length cannot move. That invariant is
    # what lets this run on bytes the operator did not author — a captured replay, a fuzz
    # template, an intercepted request — without reframing them.
    # `lower_names`: see `Env.overlay_slot`. A header the message already has keeps its name.
    def overlay(wire : Bytes, lower_names : Bool = false, & : String -> String) : Bytes
      slot = active
      return wire unless slot
      return wire if slot.passthrough?
      resolved = slot.resolve_values { |v| yield v }
      if lower_names
        resolved = resolved.copy_with(set_headers: resolved.set_headers.map { |(n, v)| {n.downcase, v} })
      end
      SessionSlot.overlay_wire(wire, resolved)
    end

    private def count_scoped(list : Array(SessionSlot)) : Int32
      list.sum(&.rules.size)
    end

    private def count_auto(list : Array(SessionSlot)) : Int32
      list.count(&.auto_refresh?)
    end

    # Does ANY slot refresh on its own before a send? Lock-free, for the same reason `scoped?`
    # is: it is the first question the before-send hook asks on every send of every sweep.
    def auto_refresh? : Bool
      @auto_count.get > 0
    end

    # ── refresh steps (#1233) ─────────────────────────────────────────────────

    # Append a Repeater session to `name`'s refresh list — the Repeater's "use as refresh for
    # slot" and the transaction-safe half of `gori run session edit --refresh`. A session
    # already in the list is not appended twice: a login that runs twice per refresh is two
    # logins, and the operator who pressed the key again meant "this one", not "again".
    # False when the write did not commit OR there is no such slot (the caller asked `find`).
    def append_refresh(name : String, repeater_id : Int64) : Bool
      mutate do |list|
        idx = list.index(&.name.==(name))
        if idx
          slot = list[idx]
          unless slot.refresh.includes?(repeater_id)
            list[idx] = slot.copy_with(refresh: slot.refresh + [repeater_id])
          end
          list
        end
      end
    end
  end
end
