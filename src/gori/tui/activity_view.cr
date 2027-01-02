require "./screen"
require "./frame"
require "./fmt"
require "./traffic_empty_state"
require "./wrap"
require "../store"
require "../plural"

module Gori::Tui
  # Project event log. Only read the feed when the Activity tab needs it.
  class ActivityView
    getter linked_event : Store::EventRow?
    # Preserve which read failed. Retrying a page from the head would lose
    # the windows already searched, while paging after a filter change would
    # mix rows from different queries.
    enum ReadFailure
      Reload
      Refresh
      Older
    end

    property read_failure : ReadFailure?

    def read_failed? : Bool
      !@read_failure.nil?
    end

    def initialize(@registry : Verb::Registry? = nil, @linked_event : Store::EventRow? = nil)
      # ACTIVITY pane: a materialized PAGE of the #124 event feed, not a live object. The
      # cursor is anchored to an event ID rather than a row index — the list is newest-first and
      # PREPENDS, so a bare index slides onto a neighbour the moment a peer's write lands and
      # `↵` then jumps somewhere the operator never selected (the failure
      # `notifications_overlay.cr` documents in full). `id` is AUTOINCREMENT and never reused.
      @act_rows = [] of Store::EventRow
      @act_sel = 0
      @act_anchor = nil.as(Int64?)      # id of the selected event
      @act_next_before = nil.as(Int64?) # resume point; nil ⇒ the feed genuinely ends here
      @act_feed_empty = true            # the FEED is empty, as opposed to the filters hiding it
      @act_scanned = 0                  # ids the scan has READ so far (for the empty sentence)
      # The newest event id page one has answered for, and the narrowing it was asked under:
      # nothing between it and the head of the list matches. A refresh reads only above it.
      @act_seen = nil.as({Int64, ActNarrowing}?)
      # Whether `↓` has walked the cursor PAST page one. The one thing that tells an empty list
      # that has looked no further than the newest window from one that has walked windows back,
      # which `@act_next_before` cannot: it is nil both for a feed whose bottom the scan reached
      # and for a feed that holds nothing at all. `refresh_activity` needs the difference —
      # rewinding a walk is a bug, adopting page one's cursor when no walk exists is required.
      @act_walked = false
      # Events that landed above a cursor parked mid-list since it was last on the head. Rendered
      # on the card border: prepending under a parked cursor is silent otherwise, and a feed that
      # has quietly stopped showing its own newest rows reads as a feed that has gone quiet.
      @act_new_above = 0
      # The event a FOLLOWING cursor sat on when a card over the tab held it there
      # (`refresh_activity(hold: true)`). A cursor still on that event is still following, so
      # the first refresh after the card closes takes it back to the head; one the operator
      # moved off it is parked like any other.
      @act_follow_held = nil.as(Int64?)
      # How much of `@act_new_above` the last held miss in `refresh_activity_head` already
      # counted. A held miss keeps the list, so the next tick walks the same pages from the same
      # head and would count that burst again; only the difference is new.
      @act_held_burst = 0
      @act_source = nil.as(String?)
      @act_level = nil.as(String?)
      @act_actor = nil.as(String?)
      @act_filter = TextField.new
      @act_querying = false
      if row = @linked_event
        @act_rows << row
        @act_anchor = row.id
        @act_feed_empty = false
      end
    end

    # --- ACTIVITY pane (#864): a human window over the #124 event feed ------------------
    #
    # The feed records every agent mutation/send plus the failures that never rose to a
    # notification (a binding that missed, a hook that failed and passed bytes through). Until
    # now its only reader was the MCP `list_events` tool, so the audit record the log exists to
    # keep was unreadable by the person whose project it describes.
    #
    # This is a PULL surface (P8): a bounded query over the log with a filter, the way History
    # is a query over flows. It is NOT a second notification channel — the ring
    # (`notifications.cr`, 100 entries, in-memory, per open project) stays the sparse interrupt,
    # and nothing here pushes, promotes, or moves a row out of it.

    # One page. Big enough that the ordinary feed arrives whole, small enough that the first
    # paint of a busy project is not waiting on 50k rows.
    ACT_PAGE = 200
    # Ceiling on the rows this pane KEEPS. The loaded list only ever grew: `prepend_activity`
    # runs on every `data_version` poll for as long as the pane is open — and the capture-lock
    # holder moves `data_version` every 3 s on an idle project — so a session left on this card
    # while an agent worked accumulated every event that agent ever wrote, and paid for it
    # twice, because each prepend reallocates and copies the whole array on the render fiber.
    # (Measured: 2 050 events written under an open pane, 2 050 rows retained.)
    #
    # 25 pages is more scrollback than anyone reads in one sitting, and nothing is LOST by
    # trimming: `@act_next_before` moves up to the last row kept, so the dropped tail pages
    # straight back in on the next `↓`. Rows at or above the cursor are never trimmed — the
    # selected event has to stay selected — so a cursor parked deep still holds its whole list.
    ACT_MAX_ROWS = 5_000
    # Divider + wrapped message rows. The feed's messages are PROSE, not labels — a binding
    # miss explains which descriptor read what and why nothing bound — so a list that only
    # truncates would show the token and drop every word of the reason.
    ACT_DETAIL_H = 4
    # Below this the card gives every row it has to the list instead. A short pane showing two
    # events and two lines of one message is worse at both jobs than a short list.
    ACT_DETAIL_MIN_H = 8

    # Cycle order for the `s` chip, `nil` = no narrowing. The sources themselves come from
    # `Store::EVENT_SOURCES` — the list next to the writer — rather than a copy here: this used
    # to be its own literal, and the keybinding help beside it had already lost `config`.
    ACT_SOURCES = [nil] + Gori::Store::EVENT_SOURCES

    # Cycle order for the `a` chip: WHICH SURFACE acted. `nil` = every actor, including the
    # events no surface produced (a background engine's own finding).
    #
    # `FlowSource::Surface`'s tokens, in the order an operator asks about them — the human's own
    # surface first, then the AI. Not a second vocabulary: `flows.source_surface` stores the
    # same three words, so "who did this" has one answer shape across the app.
    ACT_ACTORS = [nil] + Gori::FlowSource::Surface.values.map(&.token)

    # What the ACTOR column prints. `mcp` is the protocol; `agent` is the thing that acted, and
    # on a pane whose subject is "what did the AI do to my project" the actor is the useful
    # word. Safe to diverge from the stored token here — unlike History's `src:`, this filter is
    # CYCLED rather than typed, so nobody reads a label off the screen and types it back.
    def self.act_actor_label(actor : String?) : String
      case actor
      when Gori::FlowSource::Surface::Mcp.token then "agent"
      when nil                                  then "—"
      else                                           actor
      end
    end

    # The actor plus WHICH client, when the row names one (#1587): `agent · claude-code pid 4242`.
    # Two agents on one project are both `agent`; the label is what tells them apart.
    def self.act_actor_text(row : Store::EventRow) : String
      label = act_actor_label(row.actor)
      (client = row.actor_label) ? "#{label} · #{act_one_line(client)}" : label
    end

    # Cycle order for the `l` chip. From `Store::EVENT_LEVELS` — the list next to the writer —
    # for the reason ACT_SOURCES is: a copy here is a copy that drifts.
    ACT_LEVELS = [nil] + Gori::Store::EVENT_LEVELS

    # How many pages `refresh_activity` walks down looking for the row that heads the loaded list
    # before it gives up and reloads. One page is the ordinary tick; five is what keeps a burst
    # from an attached agent (a fuzz run writes hundreds of events between two polls) from
    # discarding a deeply paged list, without letting the render fiber chase an agent forever.
    ACT_CATCHUP_PAGES = 5

    # What a level chip actually matches. The feed carries TWO spellings of one level: every
    # producer writes "warn", and the Sequencer used to write "warning" because its `level`
    # symbol is the notification centre's (`:warning`) and it spelled it straight through. A chip
    # that matched its own label would hide half the warnings in the feed, and rows already
    # written cannot be respelled — so this stays even though new rows are all "warn".
    def self.act_level_set(level : String?) : Array(String)?
      return nil unless level
      level == "warn" ? ["warn", "warning"] : [level]
    end

    # Where `↵` on an event goes. A PURE function of the row so the routing is decidable
    # without a Runner (and so the shell has exactly one rule to execute).
    #
    # The producer's declared target wins. Rows that set `goto_tab` chose it deliberately —
    # Probe's H3 notice names the Probe tab even though it also carries the flow — and the rows
    # that carry only a `flow_id` are the binding failures, where the captured response IS the
    # answer. `nil` for both, and for a `goto_tab` naming no tab this build has: an unknown
    # string must not become a Symbol that `switch_tab` then fails to find.
    record ActivityTarget, tab : Symbol? = nil, session_id : Int64? = nil, flow_id : Int64? = nil

    def self.activity_target(row : Store::EventRow) : ActivityTarget?
      if (name = row.goto_tab) && !name.empty?
        if entry = Chrome::TABS.find { |(sym, _)| sym.to_s == name }
          return ActivityTarget.new(tab: entry[0], session_id: row.goto_session_id)
        end
      end
      (fid = row.flow_id) ? ActivityTarget.new(flow_id: fid) : nil
    end

    def activity_rows : Array(Store::EventRow)
      @act_rows
    end

    def activity_selected_row : Store::EventRow?
      @act_rows[@act_sel]?
    end

    def activity_source : String?
      @act_source
    end

    def activity_level : String?
      @act_level
    end

    def activity_actor : String?
      @act_actor
    end

    def activity_filtered? : Bool
      !@act_source.nil? || !@act_level.nil? || !@act_actor.nil? || !@act_filter.value.blank?
    end

    def activity_feed_empty? : Bool
      @act_feed_empty
    end

    # Thumb motion bypasses handle_click. Let the controller page the feed
    # after the drag has selected a row, just as it does for a track click.
    property on_activity_scroll : Proc(Nil)?

    def activity_more? : Bool
      !@act_next_before.nil?
    end

    # Re-read page one. THE one place `@act_rows` is replaced, called on tab entry
    # (`reload`), after a filter change, and from the external-change path — `insert_event` is
    # an ordinary insert, so a peer's write moves `PRAGMA data_version` and the poll already
    # routes here.
    #
    # `@act_feed_empty` is asked SEPARATELY, and only when a filter is on and the page came back
    # empty. `@act_rows.empty?` stops meaning "nothing has happened" the moment a narrowing is
    # applied, and the two readings send the operator opposite ways: one says the log is quiet,
    # the other says the chip is hiding it. Same shape as History's `@no_flows`.
    def reload_activity(store : Store) : Nil
      narrowing = act_narrowing
      # A cursor on the newest row FOLLOWS the head, as `prepend_activity` says: re-anchored by
      # id instead, a tab entry after events arrived put it N rows down, with the newest ones
      # scrolled off above it.
      if activity_following?
        @act_sel = 0
        @act_anchor = nil
      end
      @act_follow_held = nil
      page = activity_page(store)
      # Finish both reads before replacing the last good page.
      @act_feed_empty = feed_empty?(store, page)
      @read_failure = nil
      @act_seen = {page.through, narrowing}
      @act_rows = page.rows
      @row_text.clear
      @detail_text = nil
      @act_next_before = page.next_before
      @act_scanned = page.window
      @act_walked = false
      @act_new_above = 0 # page one IS the head again
      @act_held_burst = 0
      resolve_activity_anchor
    end

    alias ActNarrowing = {String?, String?, String?, String?}

    private def act_narrowing : ActNarrowing
      {@act_source, @act_level, @act_actor, filter_query}
    end

    # Without the payload: nothing here shows it, an agent's reply keeps up to 32 KB in it, and
    # this pane holds thousands of rows.
    private def activity_page(store : Store, before : Int64? = nil, seen : Int64? = nil) : Store::EventPage
      store.events_recent(ACT_PAGE, before, source: @act_source, seen: seen, payload: false,
        levels: ActivityView.act_level_set(@act_level), actor: @act_actor, query: filter_query)
    end

    # The id a refresh may start above, or nil when it has to read the whole window again: the
    # narrowing changed, or the row heading the list is gone (a clear, a retention sweep), which
    # only the walk in `refresh_activity_head` can tell from a burst.
    private def activity_seen(store : Store) : Int64?
      return nil unless (known = @act_seen) && known[1] == act_narrowing
      return nil if (head = @act_rows.first?) && store.event_row(head.id).nil?
      known[0]
    end

    private def feed_empty?(store, page) : Bool
      page.rows.empty? && (!activity_filtered? || store.events_recent(1).rows.empty?)
    end

    # Put the cursor back on the event it was on. Re-anchors by event id exactly as
    # `reload_env_vars` re-anchors an open edit row by KEY: the rows this cursor pointed into
    # are gone, and an index that is stale but still IN RANGE is the quiet failure — it selects
    # a different event and `↵` then acts on that one.
    private def resolve_activity_anchor : Nil
      if (id = @act_anchor) && (i = @act_rows.index { |r| r.id == id })
        @act_sel = i
      else
        clamp_act_sel
      end
      @act_anchor = activity_selected_row.try(&.id)
    end

    # Fold in events that arrived ABOVE the loaded set, keeping every page already paged in.
    #
    # `reload_activity` cannot serve the external-change poll: it re-reads page ONE and replaces
    # the list, so an operator who has paged 1 000 rows deep gets snapped back to 200 every time
    # anything commits — and `data_version` moves on our OWN captures too, so during live
    # capture (or with an agent attached, i.e. the exact situation this pane exists for) deep
    # paging becomes impossible and the cursor lands on a row nobody selected. The id anchor
    # protects the PREPEND case; it cannot protect against the list being truncated underneath it.
    #
    # An append-only feed makes the fix exact: the pages above the row that currently heads the
    # list are, by construction, entirely new, so finding that row is all prepending needs. Only
    # when it cannot be found at all — a clear, a retention sweep — is a full reload the honest
    # answer.
    #
    # An EMPTY list gets the same protection, and needs it more. A narrowing that matches nothing
    # in the newest window is walked back one window per `↓` (`activity_load_more`), and a reload
    # here would throw every walked window away — which it did: the capture-lock holder rewrites
    # the intercept bridge heartbeat every 3 s, so `data_version` moves on a project nobody is
    # touching and the walk was rewound to page one before a second `↓` could land. The pane then
    # promised, permanently, that it had looked no further than the newest 50k events, which is
    # the exact lie `no_match_guidance` exists to prevent. Nothing NEW can appear below the
    # walk either — `id` is AUTOINCREMENT, so every later insert lands above the head — so the
    # walked cursor stays correct and the new matches are all in page one.
    #
    # `hold` is `Host#list_cursor_held?`: a card is open over the tab and the verb it runs
    # (`activity.open`, `activity.copy`) reads the row under the cursor when it RUNS, so a
    # following cursor keeps its event until the card closes (see `@act_follow_held`).
    def refresh_activity(store : Store, hold : Bool = false) : Nil
      # Polling the head does not retry a failed page. Keep the warning only
      # while the same page is still next, even if new events have arrived.
      retry_before = @act_next_before if @read_failure.try(&.older?)
      refresh_rows(store, hold)
      @read_failure = nil unless retry_before && retry_before == @act_next_before
    end

    private def refresh_rows(store : Store, hold : Bool) : Nil
      seen = activity_seen(store)
      page = activity_page(store, seen: seen)
      if head = @act_rows.first?
        refresh_activity_head(store, head.id, page, hold, seen)
        return
      end

      # Nothing loaded. `@act_feed_empty` is the one thing that has to be re-asked either way:
      # the onboarding card is drawn off it, and a feed that has just received its first event
      # must stop claiming nothing has ever been recorded.
      @act_feed_empty = feed_empty?(store, page)
      @act_seen = {page.through, act_narrowing}
      # Still nothing to show. The walk, if one is in progress, is what must survive: an
      # operator who pressed `↓` through ten empty windows under a sparse narrowing has told
      # this pane how far back to look, and page one — which is all that was just read — knows
      # nothing about it. Only an UNWALKED list adopts this page's resume point; without that a
      # feed empty at open would keep `next_before = nil` and refuse to page at all.
      if page.rows.empty?
        # Clearing the entire feed also invalidates every previous window.
        @act_walked = false if @act_feed_empty
        unless @act_walked
          @act_next_before = page.next_before
          @act_scanned = page.window
        end
        return
      end

      # Page one HAS rows, so the loaded list BECOMES page one — and the resume point has to
      # become page one's with it. Keeping the walk's deep `@act_next_before` here left the two
      # describing different places: the list ended at page one's floor while the resume point
      # named a window far below it, so the first `↓` past the last row jumped the gap and every
      # matching event in between was skipped without a word. (Reachable whenever more than one
      # page of matches arrives while the list is empty and walked — an agent burst under an
      # `actor` narrowing, a job writing 200+ rows under a `source` one.) The walk's product was
      # "nothing matches down there", which page one having rows does not contradict; what it
      # costs is re-walking those windows, which `↓` does, and which is the cheap half of the
      # trade against silently losing rows.
      @act_rows = page.rows
      @act_next_before = page.next_before
      @act_scanned = page.window
      @act_walked = false
      resolve_activity_anchor
    end

    # Fold in everything that arrived above `head_id`, walking DOWN from the newest page until
    # the row that heads the loaded list turns up.
    #
    # One page covers an ordinary tick. The WALK exists because a single agent job writes events
    # faster than the poll runs, and the one-page version read "more than 200 arrived at once" as
    # "the list was truncated": one 500-event burst snapped a list paged 1 250 rows deep back to
    # 200 and dropped the cursor, by `clamp_act_sel`, on a row nobody had selected — during
    # exactly the burst this pane exists to show. Bounded all the same, because keeping a scroll
    # position while an agent is mid-fuzz is not worth an unbounded scan on the render fiber.
    private def refresh_activity_head(store : Store, head_id : Int64,
                                      page : Store::EventPage, hold : Bool, seen : Int64?) : Nil
      fresh = [] of Store::EventRow
      through = page.through
      ACT_CATCHUP_PAGES.times do |i|
        idx = page.rows.index { |r| r.id == head_id }
        # A page that read down to `seen` holds every arrival, and the head is the next match.
        idx ||= page.rows.size if seen && (page.next_before || 0_i64) <= seen + 1
        if idx
          idx.times { |j| fresh << page.rows[j] }
          @act_seen = {through, act_narrowing}
          return if fresh.empty? # nothing new above the head
          prepend_activity(fresh, hold)
          return
        end
        fresh.concat(page.rows)
        break if i == ACT_CATCHUP_PAGES - 1
        break unless before = page.next_before
        page = activity_page(store, before, seen)
      end
      # The head is gone (a peer's ⇧X, a retention sweep) or sits further back than the walk
      # goes. Either way page one is the only honest starting point left.
      #
      # Not while a card holds the cursor: a reload replaces the list, and the event the card
      # was opened over is not on page one. Keep the loaded list and announce the burst; the
      # first refresh after the card closes walks, misses again, and reloads (a following
      # cursor, still on `@act_follow_held`, then snaps to the head).
      if hold
        @act_follow_held = activity_selected_row.try(&.id) if activity_following?
        @act_new_above += {fresh.size - @act_held_burst, 0}.max
        @act_held_burst = {fresh.size, @act_held_burst}.max
        return
      end
      reload_activity(store)
    end

    # Put `fresh` on top of the loaded set, and decide what the cursor does about it.
    #
    # A cursor parked mid-list keeps its EVENT, which is the whole point of the id anchor. A
    # cursor on row 0 keeps its POSITION instead, and the two are not in tension: "the newest
    # row" is a place the operator chose to sit, so following it is what they asked for, while
    # the neighbour-slide the anchor exists to prevent is what happens to a cursor that chose a
    # particular event further down. Without this the pane silently stopped being a feed — an
    # operator watching the top saw a frozen screen while hundreds of events piled up above it.
    #
    # For that parked cursor the arrivals are still ANNOUNCED. `activity_meta` renders the count
    # on the card border, because a list that is quietly no longer at the top of its own feed is
    # the same failure in a slower form.
    private def prepend_activity(fresh : Array(Store::EventRow), hold : Bool = false) : Nil
      following = activity_following?
      @act_follow_held = nil
      if following && hold
        # A card is open over the feed: park on the event, and remember that it was following.
        @act_follow_held = activity_selected_row.try(&.id)
        @act_anchor = @act_follow_held
        following = false
      end
      arrived = fresh.size
      @act_held_burst = 0 # the head moved, so a later miss counts from the new one
      # Reuse the loaded buffer across polls. At the cap, trimming in place
      # below leaves room for the next burst and releases the dropped rows.
      @act_rows.insert_all(0, fresh)
      if following
        @act_sel = 0
        @act_anchor = @act_rows.first.id
        @act_new_above = 0
      else
        @act_new_above += arrived
        resolve_activity_anchor
      end
      trim_activity_tail
    end

    # Drop the oldest loaded rows once the list passes `ACT_MAX_ROWS`, and move the resume
    # point up to match.
    #
    # THE cut is below the cursor, never at it: the selected row must still be selected
    # afterwards, and the rows within a `↓` of it must still be there, or trimming would do to
    # the cursor exactly what a full reload does (`ProjectController#move_subtab`'s post-mortem).
    # So a cursor parked deep in the list keeps everything above it — that growth is the
    # operator's own doing and is bounded by their scrolling; what this bounds is the growth
    # NOTHING asked for, the head-following list that the poll extends by itself.
    #
    # `@act_next_before` becomes the last row KEPT, so the tail is re-read rather than skipped,
    # and `@act_walked` goes with it: the resume point is now a hand-set place further down the
    # feed, which is precisely the state a page-one refresh must not rewind.
    #
    # `@act_scanned` is deliberately left alone. It only reaches the screen through
    # `no_match_guidance`, which is drawn only for an EMPTY list, and every route from a
    # trimmed list (5 000+ rows) back to an empty one — a chip, the query bar, a clear, a lost
    # head — goes through `reload_activity`, which re-seeds it from a fresh page one.
    private def trim_activity_tail : Nil
      keep = {ACT_MAX_ROWS, @act_sel + 1 + ACT_PAGE}.max
      return if @act_rows.size <= keep
      @act_next_before = @act_rows[keep - 1].id
      @act_rows.truncate(0, keep)
      @act_walked = true
    end

    # Append the next page. Called when the cursor reaches the end of what is loaded — the page
    # can be short because the SCAN WINDOW ran out rather than the feed, so "fewer rows than
    # asked for" is not a stopping condition; `next_before` is.
    def activity_load_more(store : Store) : Bool
      return false unless before = @act_next_before
      page = activity_page(store, before)
      @read_failure = nil if @read_failure.try(&.older?)
      @act_rows.concat(page.rows)
      @act_next_before = page.next_before
      # The empty-state sentence promises the pane looked no further than this number, so every
      # window walked has to be counted — reporting only the first one understates the scan in
      # exactly the case the sentence was written for.
      @act_scanned += page.window
      # Past page one now, which is what stops the external-change poll rewinding the walk.
      @act_walked = true
      !page.rows.empty?
    end

    private def filter_query : String?
      @act_filter.value.blank? ? nil : @act_filter.value
    end

    def activity_select(d : Int32) : Nil
      n = @act_rows.size
      return if n == 0
      @act_sel = (@act_sel + d).clamp(0, n - 1)
      @act_anchor = activity_selected_row.try(&.id)
      settle_activity_new_above
    end

    def activity_select_at(idx : Int32) : Nil
      n = @act_rows.size
      return if n == 0
      @act_sel = idx.clamp(0, n - 1)
      @act_anchor = activity_selected_row.try(&.id)
      settle_activity_new_above
    end

    # Arriving back on the head clears the "N new" count and re-arms following. The count is a
    # note about rows the cursor has not seen; being on them again is what makes it seen, and
    # leaving it up would make the border keep reporting an absence the operator just closed.
    # On the head, or still on the event a card held a following cursor on (`@act_follow_held`).
    private def activity_following? : Bool
      return true if @act_sel == 0
      return false unless held = @act_follow_held
      activity_selected_row.try(&.id) == held
    end

    private def settle_activity_new_above : Nil
      @act_new_above = 0 if @act_sel == 0
    end

    # On the first row (or an empty list) → ↑ pops focus to the sub-tab strip, like the siblings.
    def activity_at_top? : Bool
      @act_sel <= 0
    end

    # True once the cursor sits on the last LOADED row — the controller's cue to page.
    def activity_at_end? : Bool
      @act_sel >= @act_rows.size - 1
    end

    # `s` / `l` cycle the chips; both reset the cursor, because the rows underneath it are about
    # to be a different set and keeping an anchor into the old one would land arbitrarily.
    def activity_cycle_source(d : Int32 = 1) : Nil
      i = ACT_SOURCES.index(@act_source) || 0
      @act_source = ACT_SOURCES[(i + d) % ACT_SOURCES.size]
      reset_activity_cursor
    end

    def activity_cycle_level(d : Int32 = 1) : Nil
      i = ACT_LEVELS.index(@act_level) || 0
      @act_level = ACT_LEVELS[(i + d) % ACT_LEVELS.size]
      reset_activity_cursor
    end

    def activity_cycle_actor(d : Int32 = 1) : Nil
      i = ACT_ACTORS.index(@act_actor) || 0
      @act_actor = ACT_ACTORS[(i + d) % ACT_ACTORS.size]
      reset_activity_cursor
    end

    def activity_clear_filters : Bool
      return false unless activity_filtered?
      @act_source = nil
      @act_level = nil
      @act_actor = nil
      @act_filter.set("")
      @act_querying = false
      reset_activity_cursor
      true
    end

    private def reset_activity_cursor : Nil
      @act_sel = 0
      @act_anchor = nil
      @act_new_above = 0
    end

    # --- ACTIVITY `/` filter bar (the OAST CALLBACKS grammar) ---
    def activity_querying? : Bool
      @act_querying
    end

    def activity_filter_field : TextField
      @act_filter
    end

    def activity_filter_start : Nil
      @act_querying = true
    end

    # ↵ keeps the query and leaves edit mode; esc clears it outright. Same contract as the
    # OAST callback filter, so `/` means one thing across the app.
    def activity_filter_commit : Nil
      @act_querying = false
      @act_filter.set_preedit("")
      reset_activity_cursor
    end

    def activity_filter_cancel : Bool
      @act_querying = false
      @act_filter.set_preedit("")
      return false if @act_filter.value.empty?
      @act_filter.set("")
      reset_activity_cursor
      true
    end

    private def clamp_act_sel : Nil
      @act_sel = @act_sel.clamp(0, {@act_rows.size - 1, 0}.max)
    end

    # --- ACTIVITY geometry. `act_list_inner` is the ONE offset source: the filter bar and the
    # detail band both eat rows off the card interior, and the draw, the row hit-test and the
    # gauge hit-test all have to agree about how many. The ENV pane's post-mortem
    # (`env_row_offset?`) is exactly this bug: two sub-modes shared a line, only the draw knew,
    # and every click landed one row off. ---

    # Whether the pane shows its FEED rather than the onboarding card: anything recorded, a
    # filter set, or the bar being typed into. That last clause is not defensive: `/` on an
    # empty feed used to open an edit mode that was never drawn, swallowing every keystroke —
    # including `s`/`l`/`c` — with the typed text visible nowhere on screen.
    #
    # Not the bar's ROW: that exists only while it is typed in (`@act_querying`, read by
    # `act_list_inner`, so the draw and both hit-tests cannot disagree). At rest the filter
    # rides the card's border (`Frame.filter_label`).
    private def act_bar_shown? : Bool
      !@act_feed_empty || activity_filtered? || @act_querying
    end

    # Rows the detail band takes, or 0 when the card cannot afford it.
    private def act_detail_h(inner : Rect) : Int32
      return 0 if inner.h < ACT_DETAIL_MIN_H || @act_rows.empty?
      ACT_DETAIL_H
    end

    private def act_list_inner(inner : Rect) : Rect
      top = inner.y + (@act_querying ? 1 : 0)
      h = inner.h - (@act_querying ? 1 : 0) - act_detail_h(inner)
      Rect.new(inner.x, top, inner.w, {h, 0}.max)
    end

    def activity_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      list = act_list_inner(rect.inset(1, 1))
      return unless list.contains?(mx, my)
      idx = scroll_for(@act_sel, @act_rows.size, list.h) + my - list.y
      idx if idx < @act_rows.size
    end

    def activity_gauge_row(rect : Rect, mx : Int32, my : Int32) : Int32?
      list = act_list_inner(rect.inset(1, 1))
      Frame.scroll_gauge_row(list, @act_rows.size, mx, my) if list.h > 0
    end

    # --- ACTIVITY render ---------------------------------------------------------------

    # Widest source the feed carries ("sequencer"). A fixed column so the messages start on one
    # line and the eye can read down them; the source is what the row is ABOUT, and a ragged
    # left edge would make the pane read as prose rather than as a log.
    ACT_SRC_W = 9
    # Below this the source column is dropped rather than squeezed: it costs 10 of the message's
    # cells, and the message is the half only this pane shows.
    ACT_SRC_MIN_W = 40
    # `agent` is the widest label the column prints (`tui`/`cli` are shorter, `—` is one cell).
    ACT_ACTOR_W = 5
    # The actor column costs 6 more cells than the source one, so it needs its own floor.
    ACT_ACTOR_MIN_W = 52

    # One slot per visible row. Consecutive indices occupy distinct slots
    # even when filters leave gaps in event ids. A one-row scroll replaces
    # just the departing row. Check the id too, since arrivals shift indices.
    # Avoid retaining a large normalized string for a single oversized cluster.
    ACT_CACHE_BYTES = 4096

    private record RowText, id : Int64, stamp : String, message : String
    @row_text = [] of RowText?
    @row_context : {Int32, {Int32, Int32, Int32}, Time::Location}?

    private def prepare_row_text(shown : Int32, width : Int32, today : Time) : Nil
      context = {width, today.date, today.location}
      return if @row_text.size == shown && @row_context == context
      @row_context = context
      @row_text = Array(RowText?).new(shown, nil)
    end

    def render(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.w < 2 || rect.h < 2
      Frame.card(screen, rect, bg: Theme.bg, border: Frame.pane_border(focused))
      @act_meta_x = render_meta(screen, rect, focused)
      render_activity_body(screen, rect, rect.inset(1, 1), focused)
    end

    private def render_meta(screen, rect, focused) : Int32?
      unless failure = @read_failure
        return Frame.border_meta(screen, rect, "", activity_meta,
          fg: @act_rows.empty? ? Theme.muted : Theme.text_bright)
      end
      return if @act_rows.empty?
      # Rows stay readable while the border explains which read failed.
      text = if failure.older?
               focused && !@act_querying && activity_at_end? ? "Older events unavailable · ↓ retry" : "Older events unavailable"
             else
               "Refresh failed · showing saved results"
             end
      Frame.border_meta(screen, rect, "", text, fg: Theme.yellow) ||
        Frame.border_meta(screen, rect, "", "Read failed", fg: Theme.yellow)
    end

    # Where the card's border summary starts this frame (nil: none drawn). The resting filter
    # label stops short of it: the summary names the chips that are ON, and grows with them.
    @act_meta_x : Int32? = nil

    # The card's border summary. Names the narrowings that are ON, because a chip filter is the
    # kind of state that turns an empty list into a lie about the project — the operator has to
    # be able to see, without pressing anything, why they are looking at four rows.
    private def activity_meta : String
      if row = @linked_event
        return "Linked event ##{row.id}"
      end
      parts = [] of String
      n = @act_rows.size
      if n == 0 && !@act_feed_empty
        parts << (activity_more? ? "#{Fmt.count(@act_scanned.to_i64)} checked" : "0 matches")
      else
        parts << (activity_more? ? "#{n}+ events" : Gori.plural(n, "event"))
      end
      # Rows that arrived above a cursor the operator parked further down. Named FIRST after the
      # count, because it is the only part of this line that is about something off-screen.
      #
      # Capped at the rows that ARE above the cursor. The stored counter is what arrived, which
      # stops being what is unseen the moment the operator scrolls up through it — without the
      # cap the border would still promise five new rows overhead to someone standing on the
      # second one. `@act_sel` shrinks as they climb, so the number empties itself out and hits
      # zero exactly at the head, which is also where the counter itself is cleared.
      new_above = {@act_new_above, @act_sel}.min
      parts << "↑#{new_above} new" if new_above > 0
      if src = @act_source
        parts << src
      end
      if lvl = @act_level
        parts << lvl
      end
      if act = @act_actor
        parts << ActivityView.act_actor_label(act)
      end
      parts.join(" · ")
    end

    private def render_activity_body(screen : Screen, card : Rect, inner : Rect, focused : Bool) : Nil
      return if inner.h <= 0 || inner.w <= 0
      render_activity_filter(screen, card, inner) if act_bar_shown?
      list = act_list_inner(inner)
      if @act_rows.empty?
        render_empty_activity(screen, list, focused)
        return
      end
      render_activity_detail(screen, card, inner, list)
      return if list.h <= 0

      today = Time.local
      scroll = scroll_for(@act_sel, @act_rows.size, list.h)
      shown = {list.h, @act_rows.size - scroll}.min
      prepare_row_text(shown, list.w, today)
      shown.times do |i|
        idx = scroll + i
        ry = list.y + i
        selected = idx == @act_sel
        # Dimmed rather than erased when focus leaves, like the SCOPE / HOST OVERRIDES lists:
        # the detail band below is about the selected row, so a card with no visible selection
        # would be showing an explanation of nothing.
        bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
        screen.fill(Rect.new(list.x, ry, list.w, 1), bg) if selected
        screen.cell(list.x, ry, selected ? '▎' : ' ', Theme.accent, bg)
        render_activity_row(screen, list, ry, idx, selected, bg, today)
      end
      Frame.scroll_gauge(screen, list, @act_rows.size, scroll, focused, native_click: true) do |pos|
        activity_select_at(pos.anchored_row(list.h // 2))
        @on_activity_scroll.try(&.call)
      end
    end

    # Keep the active query above the message. A failed read leaves the
    # previous feed state unknown, even when the last read returned no rows.
    private def render_empty_activity(screen, list, focused) : Nil
      if read_failed?
        unavailable_guidance(focused).render(screen, list, warning: true)
      elsif @act_feed_empty
        TrafficEmptyState.render(screen, list, variant: :project_activity)
      else
        no_match_guidance(focused, list.w).render(screen, list)
      end
    end

    # During input, the editor owns the keys. A menu chord would type into
    # the query and ↓ cannot page until Enter commits the search.
    private def feed_action(title, detail, focused, action, key) : EmptyGuidance
      return EmptyGuidance.new(title, detail, "Focus Activity", Shortcut.new("Enter", "↵")) unless focused
      return EmptyGuidance.new(title, detail, "Finish search", Shortcut.new("Enter", "↵")) if @act_querying
      EmptyGuidance.new(title, detail, action, key)
    end

    private def unavailable_guidance(focused : Bool) : EmptyGuidance
      if @read_failure.try(&.older?)
        return feed_action("Older events unavailable", "#{Fmt.count(@act_scanned.to_i64)} checked so far.",
          focused, "Retry older events", Shortcut.new("↓", "↓"))
      end
      action = "Refresh feed"
      if reg = @registry
        if key = Hotkeys.binding_for(reg, "activity.refresh")
          route = Shortcut.chord(key)
        elsif (verb = reg["activity.refresh"]?) && (palette = Hotkeys.binding_for(reg, "app.palette"))
          route = Shortcut.chord(palette)
          action = "#{ConsoleGlyphs.ascii? ? "->" : "→"} #{verb.title}"
        end
      end
      feed_action("Activity unavailable", "Could not read the event log.", focused, action, route)
    end

    private def no_match_guidance(focused : Bool, width : Int32) : EmptyGuidance
      # Lead with the scan bound so even a long query cannot push it off screen.
      if activity_more?
        count = Fmt.count(@act_scanned.to_i64)
        title = width >= 44 ? "No matches in the newest #{count} events" : "No matches in latest #{count}"
        return feed_action(title, activity_narrowing,
          focused, "Search older events", Shortcut.new("↓", "↓"))
      end

      title = "No events match #{activity_narrowing}"
      detail = "Other events are still in the feed."
      if focused && !@act_source && !@act_level && !@act_actor && !@act_filter.value.blank?
        # Esc releases just the text query. It leaves every chip intact.
        return EmptyGuidance.new(title, detail, "Show all events", Shortcut.new("Esc", "esc"))
      end
      route = @registry.try { |reg| Shortcut.guide(reg, "activity.clear-filters") }
      feed_action(title, detail, focused, "Clear filters", route)
    end

    # The narrowing currently in force, as a phrase a sentence can end with.
    private def activity_narrowing : String
      parts = [] of String
      parts << "source #{@act_source}" if @act_source
      parts << "level #{@act_level}" if @act_level
      parts << "actor #{ActivityView.act_actor_label(@act_actor)}" if @act_actor
      parts << "\"#{@act_filter.value}\"" unless @act_filter.value.blank?
      parts.empty? ? "the filter" : parts.join(" + ")
    end

    private def render_activity_row(screen : Screen, list : Rect, ry : Int32,
                                    idx : Int32, selected : Bool, bg : Color,
                                    today : Time) : Nil
      x = list.x + 1
      right = list.right - 1 # the scroll gauge rides the last column
      row = @act_rows[idx]
      slot = idx % @row_text.size
      cached = @row_text[slot]
      cached = nil unless cached.try(&.id) == row.id
      stamp = cached.try(&.stamp) || ActivityView.act_stamp(row.created_at, today)
      screen.text(x, ry, stamp, Theme.muted, bg)
      x += stamp.size + 1
      glyph, gc = ActivityView.act_glyph(row.level)
      screen.cell(x, ry, glyph, gc, bg)
      x += 2
      if list.w >= ACT_SRC_MIN_W
        screen.text(x, ry, row.source, Theme.muted, bg, width: ACT_SRC_W)
        x += ACT_SRC_W + 1
      end
      # WHO acted, and the AI is the one worth picking out of a scrolling list — the same
      # accent the notification center gives an agent-produced note, so one actor looks like
      # itself on both surfaces. Dropped before the source column is, because "what happened"
      # survives a narrow pane better than "who did it".
      if list.w >= ACT_ACTOR_MIN_W
        label = ActivityView.act_actor_label(row.actor)
        fg = row.actor == Gori::FlowSource::Surface::Mcp.token ? Theme.accent : Theme.muted
        screen.text(x, ry, label, fg, bg, width: ACT_ACTOR_W)
        x += ACT_ACTOR_W + 1
      end
      w = right - x
      return if w <= 0
      fg = selected ? Theme.text_bright : Theme.text
      message = cached.try(&.message) || cache_message(slot, row, stamp, w)
      screen.text(x, ry, message, fg, bg, width: w)
    end

    private def cache_message(slot, row, stamp, width) : String
      message = ActivityView.act_one_line(row.message, width, 1)
      @row_text[slot] = RowText.new(row.id, stamp, message) if message.bytesize <= ACT_CACHE_BYTES
      message
    end

    # `HH:MM:SS` for today, `MM-DD` for anything older. A bare clock on a feed that retains
    # 50k rows would read as "just now" for an event from last week; a date that never changes
    # would waste the column on the rows an operator is actually reading.
    #
    # `today` is passed IN rather than read here: this runs once per visible row per frame, and
    # `Time.local` is a timezone resolution. Asking it forty times a frame to answer a question
    # whose answer is the same for every row put two tz lookups per row on the render fiber.
    def self.act_stamp(created_at : Int64, today : Time) : String
      t = LocalTime.at(created_at) || return "   —"
      t.date == today.date ? t.to_s("%H:%M:%S") : t.to_s("   %m-%d")
    end

    # Same level vocabulary the notification center draws, so one event looks like itself
    # wherever it surfaces. "warning" is the Sequencer's spelling of "warn" (see act_level_set).
    def self.act_glyph(level : String) : {Char, Color}
      case level
      when "success"         then {'✓', Theme.green}
      when "warn", "warning" then {'⚠', Theme.yellow}
      when "error"           then {'✗', Theme.red}
      else                        {'·', Theme.muted}
      end
    end

    # Feed messages are prose and some are written across several source lines; a newline drawn
    # into a row would leave a hole in the list. The band below shows the whole thing.
    def self.act_one_line(message : String) : String
      return message if one_line?(message)
      message.scrub.gsub(/\s+/, " ").strip
    end

    # `act_one_line`, of no more of the message than fills `rows` rows of `width` columns and
    # shows that more follows. A row is drawn every frame and a message is as long as whatever
    # wrote it: with one of 260 KB on screen each frame took 7 ms.
    def self.act_one_line(message : String, width : Int32, rows : Int32) : String
      take = 2_i64 * width * (rows + 2)
      while width > 0 && take < message.bytesize
        line = act_one_line(message.byte_slice(0, take.to_i32))
        # The cut can only have changed the last row, and that one is not drawn. A head that is
        # mostly blanks or zero-width marks comes out shorter, so read further.
        return line if Wrap.layout(line, width, limit: rows + 1).rows > rows + 1
        take *= 8
      end
      act_one_line(message)
    end

    # Printable ASCII whose only blanks are single spaces between words: nothing to collapse.
    private def self.one_line?(message : String) : Bool
      blank = true
      message.each_byte do |b|
        return false if b < 0x20 || b > 0x7e || (blank && b == 0x20)
        blank = b == 0x20
      end
      !blank
    end

    # What `y` puts on the clipboard: the event as one line of plain text. A pure function of
    # the row, like `activity_target`, so it is spec-able without a Runner.
    #
    # The columns the pane DROPS when it is narrow (source, actor) are always present here —
    # a line pasted into a ticket has no pane width to excuse an absent field — and the stamp
    # is the full date, because `act_stamp`'s bare `HH:MM:SS` only reads as today on the day
    # it is read. The message is `act_one_line`, so a multi-line event is one row of text
    # rather than a paste that breaks whatever it lands in.
    def self.act_copy_line(row : Store::EventRow) : String
      at = LocalTime.format(row.created_at, "%Y-%m-%d %H:%M:%S")
      "#{at} · #{row.level} · #{row.source} · #{act_actor_text(row)} · #{act_one_line(row.message)}"
    end

    # The filter: its bar on the first interior row while it is being typed in, else its
    # label on the card's top border, short of the border summary. The keys the idle row used
    # to list (`s source`, `l level`, `a actor`, `↵ open`) are the footer's, which already
    # named every one of them.
    private def render_activity_filter(screen : Screen, card : Rect, inner : Rect) : Nil
      return if @linked_event
      return render_activity_filter_bar(screen, Rect.new(inner.x, inner.y, inner.w, 1)) if @act_querying
      Frame.filter_label(screen, card.x + 2, card.y, RowFilter.label_limit(card, @act_meta_x), @act_filter.value.strip, key: {@registry, "activity.find"})
    end

    private def render_activity_filter_bar(screen : Screen, rect : Rect) : Nil
      return if rect.empty?
      screen.fill(rect, Theme.bg)
      prefix = "filter › "
      screen.text(rect.x + 1, rect.y, prefix, Theme.accent, Theme.bg)
      base = rect.x + 1 + prefix.size
      screen.input_line(base, rect.y, @act_filter.value, @act_filter.caret, @act_filter.preedit,
        Theme.text_bright, Theme.bg, width: {rect.w - prefix.size - 2, 0}.max)
    end

    # The selected event's message in full, wrapped, under a tee divider. Drawn only when
    # `act_detail_h` reserved the rows — the geometry decides once and both halves read it.
    private def render_activity_detail(screen : Screen, card : Rect, inner : Rect, list : Rect) : Nil
      return if act_detail_h(inner) == 0
      return unless row = activity_selected_row
      Frame.tee_divider(screen, card, list.bottom, bg: Theme.bg)
      w = inner.w - 1
      return if w <= 0
      detail_lines(row, w).each_with_index do |line, i|
        screen.text(inner.x + 1, list.bottom + 1 + i, line, Theme.muted, Theme.bg, width: w)
      end
    end

    private record DetailText, id : Int64, width : Int32, lines : Array(String)
    @detail_text : DetailText?

    private def detail_lines(row : Store::EventRow, w : Int32) : Array(String)
      if (saved = @detail_text) && saved.id == row.id && saved.width == w
        return saved.lines
      end
      text = ActivityView.act_one_line(row.message, w, ACT_DETAIL_H - 1)
      if client = row.actor_label
        text = "#{ActivityView.act_one_line(client)} · #{text}"
      end
      lay = Wrap.layout(text, w, limit: ACT_DETAIL_H - 1)
      rows = {lay.rows, ACT_DETAIL_H - 1}.min
      lines = Array.new(rows) do |i|
        line = text[lay.start_of(i)...lay.end_of(i)]
        # The last drawn row carries an ellipsis when the message runs past the band, so a
        # truncated explanation cannot be read as a complete one.
        line = "#{line[0, {line.size - 1, 0}.max]}…" if i == rows - 1 && lay.rows > rows
        line
      end
      @detail_text = DetailText.new(row.id, w, lines) if text.bytesize <= ACT_CACHE_BYTES
      lines
    end

    private def scroll_for(sel : Int32, total : Int32, h : Int32) : Int32
      return 0 if total <= h || h <= 0
      (sel - h // 2).clamp(0, total - h)
    end
  end
end
