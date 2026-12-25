require "./screen"
require "./frame"
require "./geometry"
require "./viewport"
require "./row_filter"
require "./theme"
require "./fmt"
require "../url"
require "./traffic_empty_state"
require "./authorize_detail"
require "../authorize/engine"
require "../authorize/object_ids"
require "../authorize/passive"
require "../authorize/signed_out"
require "../repeater/message_lines"
require "../store/models"
require "../plural"

module Gori::Tui
  # The Authorize tab body. A LIST of captured requests, each replayed under the same set of
  # identities, plus — for the selected request — the per-identity result table and a preview
  # of one identity's response. Session-only (no project DB, see AuthorizeController).
  #
  # Two-level like Burp Autorize / Caido: the top pane is one row per REQUEST with an aggregate
  # verdict; the bottom pane drills into the selected request's identities. `Tab` moves the
  # identity sub-cursor so each identity's response can be read, and `Enter` opens that result
  # over the whole body (`AuthorizeDetail`).
  #
  # MVP ships two built-in identities — the request as-captured (baseline) and an anonymous one
  # that strips Cookie/Authorization — which already answers "is this endpoint protected at
  # all?". Custom identities are a follow-up.
  class AuthorizeView
    # One request under test, plus its run outcome. A class (not a record): `target`/`state`
    # mutate in place as the background run completes.
    class Entry
      getter id : Int32
      getter detail : Store::FlowDetail
      property target : Authorize::Target?
      property state : Symbol # :pending | :running | :done | :error | :skipped
      property error : String?
      # Why a run declined to send this request at all — a `Passive.reason_label` symbol, the
      # same vocabulary `gori run authorize` and MCP report skips in. Distinct from `error`
      # because "gori sent nothing for this one" and "the send failed" are opposite facts, and
      # a row that reads `error` for the first sends the operator hunting a network problem.
      property skip_reason : Symbol?
      # The identity revision `target` was produced under. A result from an older set is not
      # wrong — it is what those identities saw — but it no longer describes the current ones,
      # so it counts as pending again.
      property result_rev : Int32
      # Set on a row that tests object ids (`Authorize::ObjectIds`) instead of replaying the
      # capture as it is. It sits beside the ordinary row for the same flow, never in place of it.
      getter object_test : Authorize::ObjectIds::Test?

      def initialize(@id : Int32, @detail : Store::FlowDetail, @object_test : Authorize::ObjectIds::Test? = nil)
        @target = nil
        @state = :pending
        @error = nil
        @skip_reason = nil
        @result_rev = -1
      end

      # Change what an object id row tests; the result of the old test goes with it.
      def object_test=(test : Authorize::ObjectIds::Test) : Nil
        @object_test = test
        @host_path = nil
        @host_path_width = nil
        @target = nil
        @error = nil
        @skip_reason = nil
        @state = :pending
        @result_rev = -1
      end

      # Does this entry hold a result for the identity set `rev` names?
      def current?(rev : Int32) : Bool
        !@target.nil? && @result_rev == rev
      end

      def method : String
        @detail.row.method
      end

      # Built once per test: `detail` never changes, and the list measures every entry's width
      # each frame to size its HOST / PATH column.
      getter host_path : String do
        row = @detail.row
        path = @object_test.try(&.template(Authorize::ObjectIds.request_target(@detail)))
        "#{Gori::Url.authority(row.scheme, row.host, row.port)}#{path || Url.origin_path(row.target)}"
      end

      getter host_path_width : Int32 do
        Screen.draw_width(host_path)
      end

      # The one-word verdict for the master row: the state while it is not done, else the
      # aggregate across non-baseline identities — :bypass if ANY matched the baseline (the
      # row worth a look), :enforced if every one clearly differed, :review otherwise.
      #
      # `:error` covers the run that finished having compared NOTHING: every identity's send
      # failed at the socket (or the gate refused it), which leaves `same_count` at zero and
      # no `different?` verdict either, so this row used to paint `review` — the word whose
      # whole meaning is "there is something here to judge". `gori run authorize` has always
      # called that `[x] error`; the tab now agrees. See `Authorize::Target#uncompared?`.
      def verdict : Symbol
        return @state unless @state == :done
        t = @target
        return :error unless t
        non = t.compared
        # `uncompared?` covers the empty set too — a `return :review if non.empty?` used to
        # stand in front of it, and it was the tab's half of the three-way disagreement that
        # two baselines produced (CLI `[x] error`, here `review`, MCP `enforced`). `review`
        # means "there is something here to judge"; a run that compared nothing is `error` on
        # every surface. See `Authorize::Target#uncompared?`.
        return :error if t.uncompared?
        return :bypass if non.any?(&.verdict.same?)
        return :enforced if non.all?(&.verdict.different?)
        :review
      end
    end

    def self.default_identities : Array(Authorize::Identity)
      [
        Authorize::Identity.as_captured("as-captured"),
        Authorize::Identity.new("anonymous", remove_headers: ["Cookie", "Authorization"]),
      ]
    end

    getter identities : Array(Authorize::Identity)
    getter entries : Array(Entry)
    # Bumped whenever the identity set changes. An entry's result records the revision it was
    # produced under, so a result from an older set counts as PENDING again — see
    # `pending_entries`.
    getter identity_rev : Int32
    # Replaces the empty state's headline while passive replay is on. The status line that
    # announces the mode is transient and the operator is usually in a browser when it
    # matters, so the tab itself has to be able to answer "why is nothing happening".
    property passive_note : String?

    # Replace the identity set. Bumps `identity_rev`, which is what makes every result already
    # on screen count as pending again: those verdicts were produced under the OLD set, and
    # without this an operator who fixes a session cookie and presses ^R is told "every request
    # already has a result" and nothing goes out.
    def identities=(list : Array(Authorize::Identity)) : Nil
      return if list == @identities
      @identities = list
      @identity_rev += 1
    end

    def initialize(@registry : Verb::Registry? = nil)
      # {head, body, error, lines} — see `response_lines`.
      @resp_lines_memo = nil.as({Bytes?, Bytes?, String?, Array(String)}?)
      @entries = [] of Entry
      @identities = AuthorizeView.default_identities
      @identity_rev = 0
      @passive_note = nil.as(String?)
      @next_id = 0
      @sel = 0 # master (request) cursor
      # The entry the operator put the cursor on. A run re-labels rows under a `/` lens on the
      # verdict word, so the visible list reshuffles with no keypress; `visible` re-finds this.
      @sel_id = nil.as(Int32?)
      @tsel = 0 # identity sub-cursor within the selected request
      # Window offsets for the three scrolling regions. Each is DERIVED on the draw path from
      # its cursor and the rows the pane turned out to have (`Viewport`), never set by a
      # keypress — the height is only known to the renderer.
      @list_scroll = 0
      @rev = 0                # bumped on every change the `/` filter's haystack can see
      @filter = RowFilter.new # the request-list `/` filter
      @vis = [] of Int32      # visible entry indices, memoised over {rev, query}
      @vis_key = {-1, ""}
      @trial_scroll = 0
      @detail_scroll = 0
      # The request whose result is open over the body, and the pane it is read in.
      @open_id = nil.as(Int32?)
      @detail = AuthorizeDetail.new
      @crumb_hit = nil.as(Rect?)
      @stop_requested = false
    end

    # --- the opened result ------------------------------------------------------------------

    getter detail : AuthorizeDetail

    # Pinned to its REQUEST: a `/` lens can move the cursor off it when a run re-labels rows,
    # and a removed or re-tested row has no result left to read. Either closes it.
    def detail_open? : Bool
      return false unless id = @open_id
      return false unless (e = selected_entry) && e.id == id
      (e.target.try(&.trials.size) || 0) > 0
    end

    # Open the selected identity's result, on its response. False when there is none yet.
    def open_detail : Bool
      clamp_trial
      return false unless selected_trial
      @open_id = selected_entry.try(&.id)
      @detail = AuthorizeDetail.new
      true
    end

    def close_detail : Nil
      @open_id = nil
    end

    def any_requests? : Bool
      !@entries.empty?
    end

    def size : Int32
      @entries.size
    end

    # Append a request to test. Returns its entry id. Selects it, so a fresh seed is what the
    # operator lands on.
    #
    # `@next_id` is MONOTONIC and is never reset — not by `clear`, not by `remove`. It is the
    # only thing keeping a late outcome from a still-draining batch off a freshly added entry:
    # outcomes carry an entry id, and a recycled id would let one land on somebody else's row.
    def add(detail : Store::FlowDetail, object_test : Authorize::ObjectIds::Test? = nil) : Int32
      id = (@next_id += 1)
      @entries << Entry.new(id, Authorize::Round.lean(detail), object_test)
      touch
      # Land on the new seed — unless the lens hides it or a result is open, in which case the
      # cursor and scroll stay untouched on the row the operator is already reading. (Passive
      # replay adds rows on its own.)
      if !detail_open? && (idx = visible.index(@entries.size - 1))
        @sel = idx
        anchor_sel
        @tsel = 0
        @trial_scroll = 0
        @detail_scroll = 0
      else
        @sel = @sel.clamp(0, {visible.size - 1, 0}.max)
        anchor_sel
      end
      id
    end

    def filtering? : Bool
      !@filter.query.empty?
    end

    def visible_entry_id?(id : Int32) : Bool
      visible.any? { |i| @entries[i]?.try(&.id) == id }
    end

    def remove_by_id(id : Int32) : Entry?
      e = entry_by_id(id)
      return nil unless e && e.state != :running
      @entries.delete(e)
      touch
      @sel = @sel.clamp(0, {visible.size - 1, 0}.max)
      anchor_sel
      @tsel = 0
      @trial_scroll = 0
      @detail_scroll = 0
      e
    end

    def entry_by_id(id : Int32) : Entry?
      @entries.find { |e| e.id == id }
    end

    # The flow ids already queued — the dedup key for seeding. A flow id, not a URL: two
    # DIFFERENT captures of the same endpoint are different evidence (different params, body,
    # moment) and both belong in the queue; the same capture twice is a re-marking accident.
    # An object id row is not the capture queued: the ordinary replay is still to be asked for.
    def queued_flow_ids : Set(Int64)
      @entries.reject(&.object_test).map(&.detail.row.id).to_set
    end

    # Replace what an object id row tests. False when it is gone or mid-run.
    def retest_object_ids(id : Int32, test : Authorize::ObjectIds::Test) : Bool
      e = entry_by_id(id)
      return false unless e && e.state != :running
      touch
      e.object_test = test
      @tsel = 0
      @trial_scroll = 0
      @detail_scroll = 0
      true
    end

    # Every entry not currently mid-run — what "Run all" re-sends.
    def runnable : Array(Entry)
      @entries.reject { |e| e.state == :running }
    end

    # Entries with no CURRENT result — what "Run pending" sends. Three ways in: never run, a
    # previous send errored (no verdict either way), or the result predates the identity set
    # now configured.
    def pending_entries : Array(Entry)
      @entries.select { |e| pending?(e) || never_asked?(e) }
    end

    def pending_count : Int32
      @entries.count { |e| pending?(e) || never_asked?(e) }
    end

    # The run took the host for down and sent nothing for it (`Authorize::Patience`). Not for
    # passive's own re-run, which would ask a dead host for ever.
    private def never_asked?(e : Entry) : Bool
      e.state != :running && (e.target.try(&.trials.all?(&.not_asked?)) || false)
    end

    private def pending?(e : Entry) : Bool
      e.state != :running && !e.current?(@identity_rev)
    end

    # What PASSIVE's unattended re-run may pick up: pending work that has not already been
    # answered under this identity set.
    #
    # The split matters because the two callers mean different things by "unfinished". A manual
    # ^R is the operator asking again, and a request that raised — or that no identity changes
    # — is exactly what they might want to try again after a fix. Passive asks on every drain
    # tick with nobody watching, so an entry that raises (a stored h2 pseudo-header head, say,
    # which raises every time by construction) or one a run keeps declining would be
    # re-dispatched forever, one fiber and one Jobs row per tick.
    # Never an object id row: asking for another user's object is sent only when somebody asks.
    def auto_pending_entries : Array(Entry)
      @entries.select { |e| e.object_test.nil? && pending?(e) && !answered_this_rev?(e) }
    end

    # A run already gave this entry an answer OTHER than a result — it raised, or it was
    # declined — under the identity set now configured. Changing that set bumps the revision,
    # which is exactly when a retry could plausibly go differently.
    private def answered_this_rev?(e : Entry) : Bool
      (!e.error.nil? || !e.skip_reason.nil?) && e.result_rev == @identity_rev
    end

    # Remove the cursor entry. Returns false (and changes nothing) while that row is mid-run —
    # its outcome is still coming. Clamps the cursor: the new selection has a different trial
    # count, so the sub-cursor and the detail scroll cannot carry over.
    def remove_selected : Bool
      e = selected_entry
      return false unless e
      return false if e.state == :running
      @entries.delete(e)
      touch
      @sel = @sel.clamp(0, {visible.size - 1, 0}.max)
      anchor_sel
      @tsel = 0
      @trial_scroll = 0
      @detail_scroll = 0
      true
    end

    # --- stop flag (read cross-fiber by the run loop, written on the main fiber) ------------
    # Safe without a lock on the single-threaded scheduler (no -Dpreview_mt): the write is
    # visible to the run fiber at its next scheduling point. It would need an Atomic under MT.

    def stop_requested? : Bool
      @stop_requested
    end

    def request_stop : Nil
      @stop_requested = true
    end

    # Cleared at the START of a run, on the main fiber — never in the run fiber's teardown,
    # where a stop issued while it was winding down would be swallowed and the NEXT run would
    # inherit a `true` flag and refuse to send anything.
    def reset_stop : Nil
      @stop_requested = false
    end

    # Settle every entry a stopped batch left marked `:running`. TARGET-AWARE on purpose: "Run
    # all" re-runs entries that already hold a result, and `mark_running` leaves that result in
    # place — so reverting them all to `:pending` would print "pending" on the master row while
    # the detail pane still rendered the previous trials table.
    def settle_running(ids : Set(Int32)) : Nil
      touch
      @entries.each do |e|
        next unless e.state == :running && ids.includes?(e.id)
        e.state = e.target ? :done : (e.error ? :error : :pending)
      end
    end

    # How many entries of ONE batch hold a result — the honest denominator for a run summary.
    # After a stop, "no identity matched across N requests" would be a claim about requests
    # that never ran. A run summary says what THIS run did, so it
    # cannot use the queue-wide totals: after a partial run, "ran 6" over a queue of six when
    # the batch was three describes work done by earlier runs.
    def completed_in(ids : Set(Int32)) : Int32
      @entries.count { |e| ids.includes?(e.id) && !e.target.nil? }
    end

    # Every row of this batch tests object ids, so its summary speaks of objects.
    def object_tests_only?(ids : Set(Int32)) : Bool
      @entries.none? { |e| ids.includes?(e.id) && e.object_test.nil? }
    end

    # The identities the batch only ever got a sign-in for (`Authorize::SignedOut`).
    def signed_out_in(ids : Set(Int32)) : Array(String)
      tally = Authorize::SignedOut.new(@identities)
      @entries.each { |e| e.target.try { |t| tally.add(t) } if ids.includes?(e.id) }
      tally.names
    end

    def reviews_in(ids : Set(Int32)) : Int32
      @entries.sum { |e| ids.includes?(e.id) ? (e.target.try(&.compared.count(&.verdict.review?)) || 0) : 0 }
    end

    # Rows holding an answer the operator still has to act on.
    def flagged_count : Int32
      @entries.count { |e| (t = e.target) ? t.same_count > 0 || t.compared.any?(&.verdict.review?) : false }
    end

    def bypasses_in(ids : Set(Int32)) : Int32
      @entries.sum { |e| ids.includes?(e.id) ? ((t = e.target) ? t.same_count : 0) : 0 }
    end

    def mark_running(ids : Set(Int32)) : Nil
      touch
      @entries.each { |e| e.state = :running if ids.includes?(e.id) }
    end

    def apply_result(id : Int32, target : Authorize::Target, rev : Int32 = @identity_rev) : Nil
      touch
      return unless e = entry_by_id(id)
      reading = selected_trial if @sel_id == e.id && detail_open?
      e.target = target
      e.state = :done
      e.error = nil
      e.skip_reason = nil
      e.result_rev = rev
      settle_trial_cursor(e, target, reading) if @sel_id == e.id
    end

    # Where the identity cursor goes when the selected request's answers are replaced. A result
    # that is open stays on the identity (and object id) being read, wherever its row is now. An
    # object id result otherwise lands on what it found rather than on the first owner's own
    # answer.
    private def settle_trial_cursor(e : Entry, target : Authorize::Target, reading : Authorize::Trial?) : Nil
      if reading && (at = target.trials.index { |t| t.identity == reading.identity && t.object == reading.object })
        @tsel = at
      elsif e.object_test
        @tsel = target.trials.index(&.verdict.same?) || target.trials.index(&.note) || 0
        @detail_scroll = 0
      end
    end

    # A run DECLINED to send this request — no identity would change it, the capture never
    # completed, gori answered it itself. Stamped with `result_rev` for the same reason
    # `apply_error` is: the refusal holds for THIS identity set, and adding an identity that
    # sets a session is precisely what makes it worth trying again.
    #
    # Not `apply_error`: a skip is a statement about the request, an error is a statement about
    # the network, and the operator acts on them differently. The master row says `skipped` and
    # the detail pane names the reason in the same words `gori run authorize` prints.
    def apply_skip(id : Int32, reason : Symbol) : Nil
      touch
      return unless e = entry_by_id(id)
      e.state = :skipped
      e.skip_reason = reason
      e.error = nil
      # And the previous run's result GOES. Two reasons, and `settle_running` states the first
      # one: the detail pane renders a trials table whenever a target is there, so a master row
      # reading `skipped` over the verdicts of an earlier identity set is the contradiction that
      # rule exists to prevent. The second is that `current?` is target-based — a declined row
      # that kept one counted as answered, so ^R stopped offering to retry it.
      e.target = nil
      e.result_rev = @identity_rev
    end

    # A run that RAISED for this entry (as opposed to a send that failed and produced error
    # trials). `result_rev` is stamped so `pending?` counts it as answered under the current
    # identity set: without it a raising entry stayed pending forever, and passive's autorun
    # re-dispatched it — a fresh fiber and a fresh Jobs row — on every drain tick.
    #
    # Re-running it is still one keystroke: ⇧R takes every row, and changing the identity set
    # bumps the revision, which is when a retry could plausibly go differently.
    def apply_error(id : Int32, message : String, rev : Int32 = @identity_rev) : Nil
      touch
      return unless e = entry_by_id(id)
      e.state = :error
      e.error = message
      e.skip_reason = nil
      # Same rule as `apply_skip`: an `error` row must not paint the trials of the run before
      # it. ⇧R re-runs a row that already had a result, so this is reachable whenever a retry
      # raises — and the stale table said the request had been compared when it had not.
      e.target = nil
      e.result_rev = rev
    end

    # Total non-baseline identities that matched their baseline across every request — the
    # headline count the run summary states.
    # Requests in `ids` whose every send the outbound gate refused. A run made entirely of
    # these has to say so — silence there reads as "tested, nothing found".
    def blocked_in(ids : Set(Int32)) : Int32
      @entries.count { |e| ids.includes?(e.id) && (t = e.target) && t.fully_blocked? }
    end

    # Requests in `ids` that reached the socket and got nothing back — every non-baseline
    # identity's send failed. Counted apart from `blocked_in` because the two have different
    # fixes, and counted at all because a batch made of these must not summarise as "no
    # identity matched the baseline" (see `Authorize::Target#unanswered?`).
    def unanswered_in(ids : Set(Int32)) : Int32
      @entries.count { |e| ids.includes?(e.id) && (t = e.target) && t.unanswered? }
    end

    # The `unanswered_in` rows whose BASELINE answered (`Target#baseline_only_answered?`):
    # "every send failed" is not true of them, only every other identity's.
    def baseline_only_answered_in(ids : Set(Int32)) : Int32
      @entries.count { |e| ids.includes?(e.id) && (t = e.target) && t.baseline_only_answered? }
    end

    # Requests in `ids` whose BASELINE was itself refused (4xx/5xx). Counted beside the two
    # above and for the same reason: nothing on such a request could be judged against
    # anything, so it contributes no bypass and no `different`, and the summary's "no identity
    # matched the baseline" would speak for it. See `Authorize::Target#baseline_denied?`.
    def baseline_denied_in(ids : Set(Int32)) : Int32
      @entries.count do |e|
        ids.includes?(e.id) && (t = e.target) && !t.fully_blocked? && !t.unanswered? &&
          t.baseline_denied?
      end
    end

    # The first send error any unanswered batch entry recorded, for the summary line — the
    # operator's actual next step is in that string ("Connection refused", "no such host").
    def unanswered_reason_in(ids : Set(Int32)) : String?
      @entries.each do |e|
        next unless ids.includes?(e.id)
        t = e.target
        next unless t && t.unanswered?
        t.trials.each { |tr| (err = tr.summary.error) && (return err) }
      end
      nil
    end

    # The first refusal any batch entry recorded, for the summary line.
    def blocked_reason_in(ids : Set(Int32)) : String?
      @entries.each do |e|
        next unless ids.includes?(e.id)
        t = e.target
        next unless t && t.fully_blocked?
        if r = t.blocked_reason
          return r
        end
      end
      nil
    end

    # Empty the queue. Deliberately does NOT reset `@next_id` — see `add`.
    def clear : Nil
      touch
      @entries.clear
      @sel = 0
      @sel_id = nil
      @tsel = 0
      @list_scroll = 0
      @trial_scroll = 0
      @detail_scroll = 0
    end

    # True when ↑ has nowhere further to go inside the list, so the controller can hand
    # focus back to the tab bar instead. The EMPTY queue counts as the top: the placeholder
    # has no cursor at all, and leaving ↑ inert there made the tab a dead end you could
    # only leave with esc.
    def at_top? : Bool
      visible.empty? || @sel <= 0
    end

    def move_row(delta : Int32) : Nil
      n = visible.size
      return if n == 0
      close_detail
      @sel = (@sel + delta).clamp(0, n - 1)
      anchor_sel
      @tsel = 0
      @trial_scroll = 0
      @detail_scroll = 0
    end

    # Move the identity sub-cursor within the selected request (Tab). Wraps.
    def move_trial(delta : Int32) : Nil
      trials = selected_entry.try(&.target).try(&.trials)
      return unless trials && !trials.empty?
      @tsel = (@tsel + delta) % trials.size
      @detail_scroll = 0
    end

    # The sub-cursor belongs to the SELECTED request's trials, and that list changes underneath
    # it: ⇧R re-runs a row whose identity set has since lost a member, and `apply_skip` /
    # `apply_error` drop the target entirely. An index left past the end selects no trial, so
    # the table highlighted nothing and the response pane drew nothing until ⇥ was pressed.
    # Derived on the draw path next to the window offsets, for the same reason they are.
    private def clamp_trial : Nil
      n = selected_entry.try(&.target).try(&.trials.size) || 0
      return if n > 0 && @tsel < n
      @tsel = 0
      @trial_scroll = 0
    end

    def scroll_detail(delta : Int32) : Nil
      @detail_scroll = (@detail_scroll + delta).clamp(0, 100_000)
    end

    def selected_entry : Entry?
      src = visible[@sel]?
      src ? @entries[src]? : nil
    end

    # --- the request-list `/` filter ----------------------------------------------------------
    # A lens over `@entries`: `visible` is what the cursor, the list and `selected_entry` walk.
    # It is never a run scope — `pending_entries`, `mark_running`, `runnable` keep reading
    # `@entries`, so a hidden row still runs.
    getter filter : RowFilter

    # Re-anchored by entry ID, since removals shift the source indices.
    def handle_filter_key(ev : Termisu::Event::Key) : Bool
      prev = selected_entry.try(&.id)
      @filter.handle_key(ev)
      @sel = (prev && visible.index { |i| @entries[i].id == prev }) || @sel.clamp(0, {visible.size - 1, 0}.max)
      anchor_sel
      true
    end

    private def touch : Nil
      @rev += 1
    end

    private def anchor_sel : Nil
      @sel_id = selected_entry.try(&.id)
    end

    private def visible : Array(Int32)
      key = {@rev, @filter.query}
      return @vis if key == @vis_key
      @vis = (0...@entries.size).select { |i| @filter.matches?(entry_haystack(@entries[i])) }
      @vis_key = key
      if (want = @sel_id) && (j = @vis.index { |i| @entries[i].id == want })
        @sel = j
      else
        @sel = @sel.clamp(0, {@vis.size - 1, 0}.max) # the anchor is filtered out: stay on a row
      end
      @vis
    end

    # Method, host/path, the full URL and the verdict word — `bypass` / `pending` is the
    # filter an operator reaches for on a long queue.
    private def entry_haystack(e : Entry) : String
      "#{e.method} #{e.host_path} #{e.detail.row.url} #{master_verdict_label(e)}"
    end

    def selected_trial : Authorize::Trial?
      selected_entry.try(&.target).try(&.trials[@tsel]?)
    end

    def label : String
      any_requests? ? "#{@entries.size} req · #{@identities.size} id" : "Authorize"
    end

    # ── render ────────────────────────────────────────────────────────────────

    def render(screen : Screen, rect : Rect, focused : Bool) : Nil
      # Published for the hit-tests below; cleared first so a frame that draws no list (empty,
      # nothing matching) cannot leave last frame's rows clickable.
      @list_rows_rect = Rect.new(0, 0, 0, 0)
      @trial_rows_rect = Rect.new(0, 0, 0, 0)
      @crumb_hit = nil
      return render_empty(screen, rect) if @entries.empty?
      clamp_trial
      return render_open(screen, rect, focused) if detail_open?
      close_detail # one that closed itself must not come back with the cursor
      y = render_header(screen, rect, rect.y)
      # At rest the filter rides the pane's own top border, one row above and one column out.
      @filter.render_label(screen, rect.x + 1, rect.y - 1, RowFilter.label_limit(rect), @entries.size, key: {@registry, "authorize.filter"})
      if @filter.shown? && y < rect.bottom
        @filter.render_bar(screen, Rect.new(rect.x, y, rect.w, 1))
        y += 1
      end
      vis = visible
      if vis.empty? # requests exist, none match the query
        screen.text(rect.x + 1, y, @filter.no_match_line("requests"), Theme.muted, Theme.bg, width: {rect.w - 2, 0}.max) if y < rect.bottom
        return
      end
      # Split: the request list up top (bounded to half the body), the selected request's
      # identities + response below.
      # Bounded by the ROWS THIS PANE HAS, not just by a share of them: the old floor of 3
      # applied at any height, so a 3-row body drew a request row (and its selection fill) at
      # `rect.bottom` — outside the framed body, over the hint line. `rect.bottom - y` is what
      # is actually left below the header.
      avail = {rect.bottom - y, 0}.max
      list_h = (vis.size + 1).clamp(1, {rect.h // 2, 3}.max)
      list_h = {list_h, avail}.min
      list_bottom = y + list_h
      render_list(screen, rect, y, list_bottom, focused)
      divider_y = list_bottom
      render_divider(screen, rect, divider_y)
      render_detail(screen, rect.x, divider_y + 1, rect.right, rect.bottom, focused)
    end

    # --- mouse hit-tests, against the geometry the LAST frame drew --------------------

    @list_rows_rect = Rect.new(0, 0, 0, 0)
    @trial_rows_rect = Rect.new(0, 0, 0, 0)

    # The VISIBLE index of the request row under (mx, my), or nil off the list. The window is
    # the one `render_list` drew (`@list_scroll`), never re-derived here — a hit-test must
    # invert the window, not move it (the `OastController#callback_row_at` rule).
    def list_row_at(mx : Int32, my : Int32) : Int32?
      r = @list_rows_rect
      return nil if r.empty? || !r.contains?(mx, my)
      i = @list_scroll + (my - r.y)
      i >= 0 && i < visible.size ? i : nil
    end

    # The identity row under (mx, my), in the table below the list or above an opened result.
    def trial_at(mx : Int32, my : Int32) : Int32?
      r = @trial_rows_rect
      return nil if r.empty? || !r.contains?(mx, my)
      i = @trial_scroll + (my - r.y)
      i < (selected_entry.try(&.target).try(&.trials.size) || 0) ? i : nil
    end

    def select_trial(i : Int32) : Nil
      move_trial(i - @tsel)
    end

    def crumb_at?(mx : Int32, my : Int32) : Bool
      @crumb_hit.try(&.contains?(mx, my)) || false
    end

    def list_contains?(mx : Int32, my : Int32) : Bool
      r = @list_rows_rect
      !r.empty? && r.contains?(mx, my)
    end

    # Put the cursor on visible row `i` — a click. Same resets as `move_row`: the identity
    # sub-cursor and the detail scroll belong to the request they were made on.
    def select_row(i : Int32) : Nil
      n = visible.size
      return if n == 0
      close_detail
      @sel = i.clamp(0, n - 1)
      anchor_sel
      @tsel = 0
      @trial_scroll = 0
      @detail_scroll = 0
    end

    # The fewest rows an opened message keeps (chips, rule and text) for the identity table to
    # be drawn above it. Under that the crumb names the identity instead.
    OPEN_MIN_H = 9

    # {identity rows, the message pane} of an opened result.
    private def open_split(rect : Rect, count : Int32) : {Rect?, Rect}
      rows = {count, {3, rect.h // 4}.max}.min
      return {nil, rect} if rect.h < rows + 1 + OPEN_MIN_H
      {Rect.new(rect.x, rect.y, rect.w, rows),
       Rect.new(rect.x, rect.y + rows + 1, rect.w, rect.h - rows - 1)}
    end

    # The selected result over the whole body: every identity's row, and one message under them.
    private def render_open(screen : Screen, rect : Rect, focused : Bool) : Nil
      return unless (e = selected_entry) && (t = e.target) && (trial = selected_trial)
      table, body = open_split(rect, t.trials.size)
      if table
        idw, dw = trial_widths(rect.w, t)
        render_trial_rows(screen, table, t, idw, dw, focused)
        Frame.inner_divider(screen, rect, table.bottom, border: Frame.pane_border(focused))
      end
      who = trial.object ? "#{trial.identity} · id #{trial.object}" : trial.identity
      crumb = Frame::Crumb.new("AUTHORIZE", "#{e.method} #{e.host_path}", table ? nil : who)
      Frame.crumb(screen, body, crumb)
      @crumb_hit = Frame.crumb_hit_rect(body, crumb)
      @detail.render(screen, body, trial, focused)
    end

    # The shared onboarding card (figure + card, degrading to lines on a short pane), the same
    # surface every other empty tab shows — rather than three hand-centred sentences, which is
    # what this drew before and what every other tab stopped drawing.
    private def render_empty(screen : Screen, rect : Rect) : Nil
      TrafficEmptyState.render(screen, rect, variant: :authorize, title: @passive_note)
    end

    # "5 requests (2 pending) · identities: as-captured, anonymous" — the pending count is what
    # tells an operator building the queue incrementally whether ^R has anything left to send.
    private def render_header(screen : Screen, rect : Rect, y : Int32) : Int32
      ids = @identities.map(&.name).join(", ")
      pending = pending_count
      count = Gori.plural(@entries.size, "request")
      count += " (#{pending} pending)" if pending > 0
      count += " · #{visible.size} match" if @filter.active?
      screen.text(rect.x, y, "#{count} · identities: #{ids}", Theme.muted, Theme.bg, width: rect.w)
      y + 1
    end

    # One row per request: cursor · # · METHOD · host/path · aggregate verdict.
    #
    # WINDOWED. The queue is not a handful of rows an operator typed: `Send to Authorize` takes
    # every marked flow at once and passive replay fills it unattended up to `PASSIVE_CAP`
    # (200), while this pane is capped at half the body. Drawing from index 0 and breaking at
    # the bottom meant that past the fourteenth row the cursor simply left the screen — ↑/↓ went
    # on moving it, the detail pane below went on following it, and nothing on the list said
    # which request was selected or that there were any more.
    private def render_list(screen : Screen, rect : Rect, y : Int32, bottom : Int32, focused : Bool) : Nil
      return if y >= bottom # a pane with no room even for the column header
      hw = list_host_width(rect.w, @entries.max_of?(&.host_path_width) || 0)
      hdr = "  #{fit("#", 3)} #{fit("METHOD", 6)} #{fit("HOST / PATH", hw)} VERDICT"
      screen.text(rect.x, y, hdr, Theme.muted, Theme.bg, Attribute::Bold, width: rect.w)
      y += 1
      rows = {bottom - y, 0}.max
      vis = visible
      @list_scroll = Viewport.scroll_to_show(@sel, @list_scroll, rows, vis.size)
      top = y
      @list_rows_rect = Rect.new(rect.x, top, rect.w, rows)
      rows.times do |n|
        i = @list_scroll + n
        break unless (src = vis[i]?) && (e = @entries[src]?)
        selected = i == @sel
        bg = (selected && focused) ? Theme.accent_bg : Theme.bg
        screen.fill(Rect.new(rect.x, y, rect.w, 1), bg) if selected && focused
        screen.text(rect.x, y, selected ? "▎" : " ", Theme.focus_gold, bg)
        # The `#` column is the SOURCE ordinal — stable under a filter, and what an operator quotes.
        cols = " #{fit((src + 1).to_s, 3)} #{fit(e.method, 6)} #{fit(e.host_path, hw)} "
        screen.text(rect.x + 1, y, cols, Theme.text, bg, width: rect.right - (rect.x + 1))
        vx = rect.x + 1 + Screen.draw_width(cols)
        v = e.verdict
        screen.text(vx, y, master_verdict_label(e), master_verdict_color(v), bg,
          Attribute::Bold, width: rect.right - vx)
        y += 1
      end
      # `rect.right` is the framed body's own hairline — the column `scroll_gauge` draws in, the
      # same arrangement `HistoryView`'s list uses.
      Frame.scroll_gauge(screen, Rect.new(rect.x, top, rect.w, rows), vis.size,
        @list_scroll, focused) do |pos|
        select_row(pos.row)
        @list_scroll = pos.top
      end
    end

    private def render_divider(screen : Screen, rect : Rect, y : Int32) : Nil
      screen.hline(rect.x, y, rect.w, '┈', Theme.border, Theme.bg) if y < rect.bottom
    end

    # The selected request's per-identity table, then the sub-cursor identity's response.
    private def render_detail(screen : Screen, x : Int32, y : Int32, right : Int32, bottom : Int32, focused : Bool) : Nil
      return if y >= bottom
      e = selected_entry
      return unless e
      # Request line for the selected entry.
      url = e.object_test ? "#{e.detail.row.scheme}://#{e.host_path}" : e.detail.row.url
      screen.text(x, y, "#{e.method} #{url}", Theme.text_bright, Theme.bg, Attribute::Bold, width: right - x)
      y += 1
      # Every row below re-checks: `bottom` is the pane's edge, and a short body can run out
      # between any two of these writes. Nothing downstream clips for us — `Screen` bounds-checks
      # against the TERMINAL, so an overrun lands on the hint line rather than being dropped.
      return if y >= bottom
      t = e.target
      unless t
        screen.text(x, y, no_result_note(e), Theme.muted, Theme.bg, width: right - x)
        return
      end
      # The table gets what it needs up to a BUDGET, and the response preview keeps the rest.
      # Without one, a set of eight identities filled the pane and the response — the thing the
      # sub-cursor exists to read — never drew at all, on the exact configuration that has the
      # most to compare.
      #
      # HALF the region, the same split `render` makes between the request list and this pane,
      # rather than "everything but N rows reserved for the response". A fixed reservation
      # squeezes a table that fits perfectly well: two identities under a six-row region need
      # three rows and would have been windowed down to two to buy the response a line it did
      # not need. Half only ever bites once the table is bigger than the pane can seat anyway.
      # `table_h` counts the column header, and the floor of 2 is header + one row.
      avail = bottom - y
      table_h = {t.trials.size + 1, {avail // 2, 2}.max}.min
      y = render_trials(screen, x, y, right, y + table_h, t, focused)
      return if y >= bottom
      render_response(screen, x, y, right, bottom)
    end

    # WINDOWED on the sub-cursor for the same reason the request list is: ⇥ walks identities,
    # and a set with more of them than the table has rows moved the cursor onto a row that was
    # not drawn — no highlight anywhere, and the response pane below following an identity the
    # operator could not see named.
    private def render_trials(screen : Screen, x : Int32, y : Int32, right : Int32, bottom : Int32,
                              t : Authorize::Target, focused : Bool) : Int32
      return y if y >= bottom
      idw, dw = trial_widths(right - x, t)
      id_hdr = idw > 0 ? "#{fit("ID", idw)} " : ""
      hdr = "  #{fit("IDENTITY", 14)} #{id_hdr}#{fit("STATUS", 7)} #{fit("SIZE", 9)} #{fit("Δ VS BASELINE", dw)} VERDICT"
      screen.text(x, y, hdr, Theme.muted, Theme.bg, Attribute::Bold, width: right - x)
      y += 1
      render_trial_rows(screen, Rect.new(x, y, right - x, {bottom - y, 0}.max), t, idw, dw, focused)
    end

    # The ID and Δ columns of `t`'s table at width `w`.
    private def trial_widths(w : Int32, t : Authorize::Target) : {Int32, Int32}
      idw = object_id_width(t)
      {idw, trial_delta_width(w - (idw + idw.sign), t.trials.max_of? { |tr| Screen.draw_width(tr.delta || "—") } || 0)}
    end

    # The identity rows alone, windowed on the sub-cursor. Returns the y past the last one.
    private def render_trial_rows(screen : Screen, rect : Rect, t : Authorize::Target,
                                  idw : Int32, dw : Int32, focused : Bool) : Int32
      x, y = rect.x, rect.y
      @trial_scroll = Viewport.scroll_to_show(@tsel, @trial_scroll, rect.h, t.trials.size)
      @trial_rows_rect = rect
      rect.h.times do |n|
        i = @trial_scroll + n
        break unless trial = t.trials[i]?
        sub = i == @tsel
        bg = (sub && focused) ? Theme.accent_bg : Theme.bg
        screen.fill(Rect.new(x, y, rect.w, 1), bg) if sub && focused
        screen.text(x, y, sub ? "▎" : " ", Theme.focus_gold, bg)
        cols = trial_columns(trial, idw, dw)
        screen.text(x + 1, y, cols, Theme.text, bg, width: rect.right - (x + 1))
        vx = x + 1 + Screen.draw_width(cols)
        screen.text(vx, y, trial_verdict_label(trial.verdict), trial_verdict_color(trial.verdict), bg,
          Attribute::Bold, width: rect.right - vx)
        y += 1
      end
      Frame.scroll_gauge(screen, rect, t.trials.size, @trial_scroll, focused) do |pos|
        move_trial(pos.row - @tsel)
        @trial_scroll = pos.top
      end
      y
    end

    # Everything a result row says before its verdict.
    private def trial_columns(trial : Authorize::Trial, idw : Int32, dw : Int32) : String
      size = trial.meta.size.try { |s| Repeater::ExchangeMeta::Format.bytes(s) } || "—"
      object = idw > 0 ? "#{fit_ends(trial.object || "", idw)} " : ""
      " #{fit(trial.identity, 14)} #{object}#{fit(trial.meta.status_text, 7)} " \
      "#{fit(size, 9)} #{fit(trial.delta || "—", dw)} "
    end

    private def render_response(screen : Screen, x : Int32, y : Int32, right : Int32, bottom : Int32) : Nil
      trial = selected_trial
      return unless trial
      return if y >= bottom
      screen.hline(x, y, right - x, '┈', Theme.border, Theme.bg)
      y += 1
      return if y >= bottom
      summary = trial.summary
      head = "#{trial.identity} · #{trial.meta.line}"
      head += " · #{summary.error}" if summary.error
      screen.text(x, y, head, Theme.text_bright, Theme.bg, Attribute::Bold, width: right - x)
      y += 1
      if (note = trial.note) && y < bottom
        screen.text(x, y, note, Theme.yellow, Theme.bg, width: right - x)
        y += 1
      end
      top = y
      lines = response_lines(trial, summary.error)
      # CLAMPED to the last page, here rather than at the keypress — `scroll_detail` is called
      # from ⇟ and the wheel, neither of which knows how many lines this response has or how
      # tall the pane is. Unclamped, a couple of page-downs put the offset past the end and the
      # pane went blank with nothing to say why and no ↓ left to press.
      rows = {bottom - y, 0}.max
      @detail_scroll = Viewport.clamp_scroll(@detail_scroll, rows, lines.size)
      shown = lines[@detail_scroll..]? || [] of String
      shown.each do |ln|
        break if y >= bottom
        screen.text(x, y, ln, Theme.text, Theme.bg, width: right - x)
        y += 1
      end
      Frame.scroll_gauge(screen, Rect.new(x, top, right - x, rows), lines.size,
        @detail_scroll, false) { |pos| @detail_scroll = pos.top }
    end

    # The selected trial's response lines, memoized on the bytes they came from: this runs every
    # frame, and the projection decodes the body and digests a binary one (#1162).
    #
    # Matched by IDENTITY (same buffer, same length), not content, which would cost what the memo
    # saves. The memo holds the slices themselves, so a buffer it matched cannot be freed and its
    # address reused by different bytes.
    private def response_lines(trial : Authorize::Trial, error : String?) : Array(String)
      head = trial.response_head
      body = trial.response_body
      if (memo = @resp_lines_memo) && AuthorizeDetail.same_bytes?(memo[0], head) &&
         AuthorizeDetail.same_bytes?(memo[1], body) && memo[2] == error
        return memo[3]
      end
      lines = Repeater::MessageLines.of(head, body, decode: true, error: error)
      @resp_lines_memo = {head, body, error, lines}
      lines
    end

    # ── labels / colours ────────────────────────────────────────────────────────

    # Why this request has no result yet, in the words the operator can act on. A skip is
    # NAMED (`Passive.reason_label`, the same sentence `gori run authorize` prints) rather than
    # left as a blank row: "gori declined to send this" and "this has not run yet" are
    # different facts, and the second one is what an unexplained empty pane reads as.
    private def no_result_note(e : Entry) : String
      return "running…" if e.state == :running
      if reason = e.skip_reason
        return "skipped — #{Authorize::Passive.reason_label(reason)}"
      end
      e.error || "not run yet — #{Shortcut.badge(@registry, "authorize.run", "^R")} runs it"
    end

    # The verdict, and how many identities it does not speak for.
    private def master_verdict_label(e : Entry) : String
      label = master_verdict_word(e)
      n = e.verdict.in?(:bypass, :enforced, :review) ? (e.target.try(&.untested_count) || 0) : 0
      n > 0 ? "#{label} · #{n} not tested" : label
    end

    private def master_verdict_word(e : Entry) : String
      case e.verdict
      when :bypass   then "⚠ #{same_count(e)} same"
      when :enforced then "enforced"
      when :review   then "review"
      when :running  then "running…"
      when :pending  then "pending"
      when :error    then "error"
      when :skipped  then "skipped"
      else                "—"
      end
    end

    private def same_count(e : Entry) : Int32
      (t = e.target) ? t.same_count : 0
    end

    private def master_verdict_color(v : Symbol) : Color
      case v
      when :bypass   then Theme.red
      when :enforced then Theme.green
      when :review   then Theme.yellow
      when :running  then Theme.yellow
      else                Theme.muted
      end
    end

    private def trial_verdict_label(v : Authorize::Verdict) : String
      case v
      in .same?      then "⚠ same"
      in .different? then "different"
      in .review?    then "review"
      in .error?     then "error"
      in .baseline?  then "baseline"
      in .no_effect? then "no effect"
      end
    end

    private def trial_verdict_color(v : Authorize::Verdict) : Color
      case v
      in .same?      then Theme.red
      in .different? then Theme.green
      in .review?    then Theme.yellow
      in .error?     then Theme.muted
      in .baseline?  then Theme.focus_gold
      in .no_effect? then Theme.muted
      end
    end

    # The columns a row keeps for its VERDICT: the widest label either table draws
    # (`⚠ 12 same`, `different`) plus a cell of air. VERDICT is the answer this tab exists
    # for, so the elastic column — HOST / PATH, Δ VS BASELINE — gives way first: a fixed
    # 38/22 pushed the verdict off the card under ~62 columns, and cut every delta to its
    # status half even on a 140-column terminal (#1433).
    VERDICT_W = 11

    # HOST / PATH is as wide as the widest one (over EVERY entry, so the column holds still
    # while the list scrolls), within what the `▎ ### METHOD ` prefix (14 cells) and VERDICT
    # leave, and floored so a narrow pane still names the host.
    private def list_host_width(w : Int32, widest : Int32) : Int32
      verdict_w = @entries.max_of? { |e| Screen.display_width(master_verdict_label(e)) + 1 } || 0
      elastic_width(w - 14 - {VERDICT_W, verdict_w}.max, widest, "HOST / PATH")
    end

    # Δ VS BASELINE the same way, after the cursor, IDENTITY, STATUS and SIZE (36 cells).
    private def trial_delta_width(w : Int32, widest : Int32) : Int32
      elastic_width(w - 36 - VERDICT_W, widest, "Δ VS BASELINE")
    end

    # The ID column an object id result has, as wide as its ids up to `OBJECT_ID_W`; 0 on an
    # ordinary result, which has none.
    OBJECT_ID_W = 13

    private def object_id_width(t : Authorize::Target) : Int32
      return 0 unless t.object_position
      widest = t.trials.max_of? { |tr| Screen.draw_width(tr.object || "") } || 0
      widest.clamp(2, OBJECT_ID_W)
    end

    # `fit` keeping both ends: two ids of one shape (`ORD-2026-0001`) differ at the tail, and
    # two UUIDs at either.
    private def fit_ends(s : String, w : Int32) : String
      width = Screen.draw_width(s)
      return fit(s, w) if width <= w
      tail_w = w // 2
      tail_at = Screen.column_for(s, width - tail_w)
      tail_at += 1 if Screen.draw_width(s[tail_at..]) > tail_w # the cut fell inside a wide glyph
      fit("#{s[0, Screen.column_for(s, w - tail_w - 1)]}…#{s[tail_at..]}", w)
    end

    private def elastic_width(room : Int32, widest : Int32, header : String) : Int32
      { {widest, Screen.draw_width(header)}.max, {room, 8}.max }.min
    end

    # One column, cut and padded to `w` DISPLAY COLUMNS — never characters. The rows here are
    # laid out by measuring the text before them (`vx = … + draw_width(cols)`), so a name or a
    # path of Hangul or CJK, which is one char and TWO columns per glyph, used to push VERDICT
    # off its column and over the text to its left. `column_for` is the exact inverse of
    # `draw_width` at cluster boundaries, so the cut can never split a wide glyph — the same
    # idiom `sitemap_view`'s tag stub and `comparer_view#slot_short` use.
    #
    # It also PADS, which `sprintf("%-14s")` did in characters and did not do at all when the
    # value was over budget: a long `Δ vs baseline` or an unexpected status text overflowed its
    # field and shifted the column after it.
    private def fit(s : String, w : Int32) : String
      return "" if w <= 0
      width = Screen.draw_width(s)
      if width > w
        s = "#{s[0, Screen.column_for(s, w - 1)]}…"
        width = Screen.draw_width(s)
      end
      width < w ? s + " " * (w - width) : s
    end
  end
end
