require "db"

module Gori
  class Store
    # --- read API (go straight through the pool; WAL allows concurrent reads) -

    # Which sides the operator edited at Intercept, as one column: 1 = the request (V44), 2 = the
    # response (V54), 3 = both. A primary-key probe into each side table, so the list still reads
    # every other column from `idx_flows_list`. `Store#read_row` splits it.
    INTERCEPT_EDITED = "(EXISTS (SELECT 1 FROM intercept_originals o WHERE o.flow_id = flows.id) + " \
                       "2 * EXISTS (SELECT 1 FROM intercept_response_originals r WHERE r.flow_id = flows.id))"
    # The Match&Replace rules that changed this flow (V49), as `scope/id` joined by commas, or
    # NULL for the flow no rule touched. A primary-key range probe, like `INTERCEPT_EDITED`. Not
    # DISTINCT, which costs every list read a temp B-tree: `read_row` drops the rare repeat (a
    # rule whose target was edited mid-flow, recorded on both sides).
    RULE_HITS = "(SELECT group_concat(h.scope || '/' || h.rule_id) FROM flow_rule_hits h WHERE h.flow_id = flows.id)"
    # The client tag a flow's proxy credential named (V55), or NULL. A primary-key probe, like
    # `INTERCEPT_EDITED`.
    CLIENT_TAG = "(SELECT c.tag FROM flow_clients c WHERE c.flow_id = flows.id)"

    SELECT_ROW = <<-SQL
      SELECT id, created_at, scheme, method, host, port, target, status,
             request_size, response_size, state, duration_us, content_type,
             short_circuited, advisory, request_content_type, connect_protocol,
             source, source_surface, source_ref, #{INTERCEPT_EDITED}, #{RULE_HITS}, #{CLIENT_TAG}
      FROM flows
      SQL

    # `rows` with the two columns a list read leaves out: `FlowRow#ttfb_us`, and `FlowRow#error`
    # on the Error/Aborted ones (#1680). One keyed read per 500 ids. Not in `SELECT_ROW`: both sit
    # after the body BLOBs and outside `idx_flows_list`, so reading them walks each row's overflow
    # chain. A probe per listed row made a 1000-row page holding 500 MB of bodies 91 ms instead of
    # 1.2. So only what prints them asks: the machine row feeds (`gori run history`/`capture`,
    # MCP), a TTFB ranking, and the History rows on screen while the TTFB column is. `control` as
    # on `search`: a full page of them is worth yielding in.
    def with_late_columns(rows : Array(FlowRow), control : QueryControl? = nil) : Array(FlowRow)
      return [] of FlowRow if rows.empty?
      late = Hash(Int64, {Int64?, String?}).new(initial_capacity: rows.size)
      # Bind IDs directly. A slice of 500 full FlowRow values used to be
      # allocated even for a one-row page.
      0.step(to: rows.size - 1, by: 500) do |start|
        count = Math.min(rows.size - start, 500)
        ids = Array(DB::Any).new(count) { |i| rows[start + i].id.as(DB::Any) }
        controlled_query("SELECT id, ttfb_us, error FROM flows WHERE id IN (#{placeholders(count)})",
          ids, control) do |rs|
          rs.each { late[rs.read(Int64)] = {rs.read(Int64?), rs.read(String?)} }
        end
      end
      rows.map do |r|
        next r unless found = late[r.id]?
        fill_late_columns(r, found[0], found[1])
      end
    end

    private def fill_late_columns(row : FlowRow, ttfb : Int64?, error : String?) : FlowRow
      row.with_late_columns(ttfb, row.state.error? || row.state.aborted? ? error : nil)
    end

    # Bound prefetched heads to 1 MiB per batch. An unusually large head is
    # read in full only when its row is emitted, never truncated for export.
    private HISTORY_BATCH      = 64
    private HISTORY_HEAD_BYTES = 16 * 1024

    # Optional list cells live outside the covering index. Read them only
    # for visible ids, keeping the capture identity with the values so a
    # replaced row cannot populate an earlier row's memo.
    @[Flags]
    enum HistoryField
      Ttfb
      RequestHead
      ResponseHead
    end

    record HistoryFields, id : Int64, created_at : Int64, state : FlowState, status : Int32?,
      ttfb_us : Int64?, request_head : Bytes?, response_head : Bytes?

    def each_history_fields(ids : Array(Int64), fields : HistoryField, & : HistoryFields ->) : Nil
      return if ids.empty? || fields.none?
      timing = fields.ttfb? ? "ttfb_us" : "NULL"
      request = fields.request_head? ? "request_head" : "NULL"
      response = fields.response_head? ? "response_head" : "NULL"
      ids.each_slice({ids.size, HISTORY_BATCH}.min, reuse: true) do |batch|
        sql = "SELECT id, created_at, state, status, #{timing}, #{request}, #{response} " \
              "FROM flows WHERE id IN (#{placeholders(batch.size)})"
        @db.query(sql, args: batch) do |rs|
          rs.each do
            yield HistoryFields.new(rs.read(Int64), rs.read(Int64), FlowState.new(rs.read(Int32)),
              rs.read(Int32?), rs.read(Int64?), rs.read(Bytes?), rs.read(Bytes?))
          end
        end
      end
    end

    # JSON History needs the same late columns plus the request head. Release
    # the query before yielding so custom columns can do their own store reads.
    def each_history_row(rows : Array(FlowRow), &) : Nil
      return if rows.empty?
      index = 0
      rows.each_slice(Math.min(rows.size, HISTORY_BATCH), reuse: true) do |slice|
        details = history_details(slice)
        slice.each do |row|
          # Keep the original row with no head if a peer removed it.
          head = nil
          if fields = details[row.id]?
            row = fill_late_columns(row, fields[0], fields[1])
            head = fields[2] || request_head(row.id)
          end
          yield row, head, index
          index += 1
        end
      end
    end

    private def history_details(rows : Array(FlowRow)) : Hash(Int64, {Int64?, String?, Bytes?})
      details = Hash(Int64, {Int64?, String?, Bytes?}).new(initial_capacity: rows.size)
      marks = placeholders(rows.size)
      @db.query(<<-SQL, args: rows.map(&.id)) do |rs|
        SELECT id, ttfb_us, error,
               CASE WHEN length(request_head) <= #{HISTORY_HEAD_BYTES} THEN request_head END
        FROM flows WHERE id IN (#{marks})
        SQL
        rs.each { details[rs.read(Int64)] = {rs.read(Int64?), rs.read(String?), rs.read(Bytes?)} }
      end
      details
    end

    # Nonempty IN lists. The partial final batch needs its own arity.
    private def placeholders(count : Int32) : String
      "?," * (count - 1) + "?"
    end

    # Newest-first page of the History list. `before_id` is a cursor for paging
    # into older rows (stable as new rows append, unlike OFFSET). `since_id` is the
    # opposite FORWARD cursor (id > since_id, OLDEST-first) so a caller — e.g. the #124
    # MCP feed — can tail NEW flows exactly-once. The two are mutually exclusive; when
    # both are given since_id wins (the MCP layer rejects the combination up front).
    def recent_flows(limit : Int32, before_id : Int64? = nil, since_id : Int64? = nil) : Array(FlowRow)
      rows = [] of FlowRow
      sql, args = if since_id
                    {"#{SELECT_ROW} WHERE id > ? ORDER BY id ASC LIMIT ?", [since_id, limit] of DB::Any}
                  elsif before_id
                    {"#{SELECT_ROW} WHERE id < ? ORDER BY id DESC LIMIT ?", [before_id, limit] of DB::Any}
                  else
                    {"#{SELECT_ROW} ORDER BY id DESC LIMIT ?", [limit] of DB::Any}
                  end
      @db.query(sql, args: args) do |rs|
        rs.each { rows << read_row(rs) }
      end
      rows
    end

    # What `ranked` orders by, highest first.
    enum Rank
      Slowest # duration_us
      Ttfb    # time to first byte
      Largest # request + response bytes, the `size` a row prints and `size:` filters on

      def column : String
        case self
        when .slowest? then "duration_us"
        when .ttfb?    then "ttfb_us"
        else                "(request_size + COALESCE(response_size, 0))"
        end
      end

      # `column` DESC then id DESC, over rows already read: SQLite puts a NULL last under DESC.
      def compare(a : FlowRow, b : FlowRow) : Int32
        x, y = value(a), value(b)
        return b.id <=> a.id if x == y
        return 1 if x.nil?
        return -1 if y.nil?
        y <=> x
      end

      private def value(row : FlowRow) : Int64?
        case self
        when .slowest? then row.duration_us
        when .ttfb?    then row.ttfb_us
        else                row.size
        end
      end
    end

    # The flows matching `filter` (every flow when nil) ranked by `by`, highest first and ties
    # newest first: "the slowest request", "the largest response". An agent without it hunted
    # the slowest flow with `dur:>N` guesses, five calls for one row. A top-N, not a pager: a
    # rank is not stable while capture appends, so it takes no cursor. Duration and size sit in
    # `idx_flows_list` (V37); sorting by TTFB reads the flow table.
    # A flow with no response yet ranks last by duration,
    # and by its request bytes by size, as `size:` counts it. Raises on a failed query.
    def ranked(filter : QL::Filter?, by : Rank, limit : Int32, control : QueryControl? = nil, *,
               expected_rows : Int32 = 0) : Array(FlowRow)
      args = filter ? filter.args.dup : [] of DB::Any
      args << limit
      rows = Array(FlowRow).new(expected_rows)
      controlled_query(Store.ranked_sql(filter, by), args, control) do |rs|
        rs.each { rows << read_row(rs) }
      end
      rows = with_late_columns(rows, control) if by.ttfb?
      rows.sort! { |a, b| by.compare(a, b) }
    end

    # The sort carries only ids: a whole projected row per candidate cost 5-8x the scan when
    # later flows keep outranking earlier ones (338 -> 45 ms at 100k flows). The rows are then
    # read by id, in no order. INDEXED BY because SQLite takes the rowid for an `id IN`, and
    # that reads the table past each row's body. Public for the plan pin, like `search_sql`.
    def self.ranked_sql(filter : QL::Filter?, by : Rank) : String
      "#{SELECT_ROW} INDEXED BY idx_flows_list WHERE id IN (SELECT id FROM flows " \
      "#{filter ? "WHERE #{filter.sql} " : ""}ORDER BY #{by.column} DESC, id DESC LIMIT ?)"
    end

    # The statement `search` runs, and its bound values. Public for the plan pins in
    # `spec/store/list_index_spec.cr`, which must read the SQL this builds, not a copy of it.
    def search_sql(filter : QL::Filter, limit : Int32, before_id : Int64? = nil,
                   since_id : Int64? = nil) : {String, Array(DB::Any)}
      args = filter.args.dup
      from = "#{SELECT_ROW} WHERE (#{filter.sql})"
      id = "id"
      if since_id
        args << since_id
        args << limit
        {"#{from} AND #{id} > ? ORDER BY #{id} ASC LIMIT ?", args}
      elsif before_id
        args << before_id
        args << limit
        {"#{from} AND #{id} < ? ORDER BY #{id} DESC LIMIT ?", args}
      else
        args << limit
        {"#{from} ORDER BY #{id} DESC LIMIT ?", args}
      end
    end

    # Newest-first flows matching a compiled QL filter. `before_id` is a cursor for
    # paging into older matches (stable as new rows append, unlike OFFSET).
    # `raise_on_error` propagates a SQLite execution failure (a malformed term,
    # or a pathological query hitting SQLite's expression-tree-depth limit) instead of
    # degrading to no matches. History and one-shot callers pass true so a failed
    # query is reported distinctly from a genuinely empty result. `control` opts
    # into cooperative execution; QueryCancelled always propagates, even when
    # raise_on_error is false, because cancellation is never an empty result.
    def search(filter : QL::Filter, limit : Int32, before_id : Int64? = nil, since_id : Int64? = nil, *,
               raise_on_error : Bool = false, control : QueryControl? = nil, expected_rows : Int32 = 0) : Array(FlowRow)
      rows = Array(FlowRow).new(expected_rows)
      sql, args = search_sql(filter, limit, before_id, since_id)
      controlled_query(sql, args, control) do |rs|
        rs.each { rows << read_row(rs) }
      end
      rows
    rescue ex
      raise ex if ex.is_a?(QueryCancelled)
      raise ex if raise_on_error
      # Degrade to no matches (the live TUI must never crash the render loop). Route to gori.log
      # via Log, NOT STDERR: in TUI mode STDERR is the alternate screen, so a write there prints
      # ON TOP of the frame and garbles it until a resize (#411). The CLI passes raise_on_error.
      ::Log.warn { "search failed: #{ex.message}" }
      [] of FlowRow
    end

    # Match literal words against the flow label before limiting the result window.
    # Use the same Unicode fold as the label's in-memory substring filter.
    def search_flow_labels(query : String, filter : QL::Filter, limit : Int32, *,
                           control : QueryControl) : Array(FlowRow)
      label = "(method || ' ' || host || #{QL::PATH_EXPR} || ' ' || coalesce(status, ''))"
      terms = query.split.uniq!
      unless terms.empty?
        predicate = Array.new(terms.size, "gori_ci_contains(#{label}, ?)").join(" AND ")
        filter = QL.and(filter, QL::Filter.new(predicate, terms.map(&.as(DB::Any))))
      end
      search(filter, limit, raise_on_error: true, control: control)
    end

    # How many flows match `filter`: `search` without the rows, for a caller whose question is a
    # number (#1648). The same WHERE clause `search` runs, so a count and a page cannot disagree
    # about what matched. Raises on a failed query rather than degrading like `search`: a 0 that
    # means "the query did not run" is a wrong answer wearing a right one's clothes. `control`
    # as on `search`: a COUNT over a big table is the same full scan, and must yield (P6).
    def count_matching(filter : QL::Filter, control : QueryControl? = nil) : Int64
      count = 0_i64
      controlled_query("SELECT COUNT(*) FROM flows WHERE #{filter.sql}", filter.args.dup, control) do |rs|
        rs.each { count = rs.read(Int64) }
      end
      count
    end

    # Every flow id matching `filter` (all of them when nil), oldest first: `search` without the
    # rows, for a scan that reads each flow itself. Selecting rows to keep only their ids held
    # 200k FlowRows at once on a whole-capture `probe_scan`. Raises on a failed query, like
    # `search(raise_on_error: true)`, the call it replaces.
    def flow_ids(filter : QL::Filter?, control : QueryControl? = nil) : Array(Int64)
      ids = [] of Int64
      sql, args = filter ? {"SELECT id FROM flows WHERE #{filter.sql} ORDER BY id ASC", filter.args.dup} : {"SELECT id FROM flows ORDER BY id ASC", [] of DB::Any}
      controlled_query(sql, args, control) do |rs|
        rs.each { ids << rs.read(Int64) }
      end
      ids
    end

    # Which of `ids` satisfy `filter` — the id-scoped form of `search`, for a caller that already
    # HAS its rows and needs an answer the row projection cannot give (Colormarker asking
    # `body:`/`header:`/`size:` of a screenful of History rows). Bounded by the caller's window,
    # never by the table: the id list IS the scan.
    #
    # nil — not an empty set — when the query could not run, because the two mean opposite things
    # to the caller. An empty set is "none of these match" and is worth caching; a failure is "no
    # answer", and caching it as "no match" would silently unpaint rows for the rest of the
    # session. Same degrade-and-log contract `search` has (the live render loop must never crash),
    # with the one distinction its Array return could not express.
    def ids_matching(filter : QL::Filter, ids : Array(Int64)) : Set(Int64)?
      # NOT named `out`: `out` is a Crystal keyword, and `return out if …` parses as an out-param.
      hits = Set(Int64).new
      return hits if ids.empty?
      args = filter.args.dup
      ids.each { |i| args << i }
      placeholders = Array.new(ids.size, "?").join(',')
      @db.query("SELECT id FROM flows WHERE (#{filter.sql}) AND id IN (#{placeholders})",
        args: args) do |rs|
        rs.each { hits << rs.read(Int64) }
      end
      hits
    rescue ex
      # Routed to gori.log, never STDERR: in TUI mode STDERR is the alternate screen (see `search`).
      ::Log.warn { "id-scoped match failed: #{ex.message}" }
      nil
    end

    EVENT_COLS            = "id, created_at, source, kind, level, message, goto_tab, goto_session_id, flow_id, payload, actor, actor_label"
    EVENT_COLS_NO_PAYLOAD = EVENT_COLS.sub("payload", "NULL")

    # The Overview preview needs only a few rows at the head, without the
    # scan bounds and paging metadata of a filtered Activity page.
    def latest_events(limit : Int32) : Array(EventRow)
      rows = [] of EventRow
      @db.query("SELECT #{EVENT_COLS} FROM events ORDER BY id DESC LIMIT ?", limit.clamp(1, 500)) do |rs|
        rs.each { rows << read_event(rs) }
      end
      rows
    end

    # A link may refer to an event outside the current page or filters.
    def event_row(id : Int64) : EventRow?
      @db.query_one?("SELECT #{EVENT_COLS} FROM events WHERE id = ?", id) { |rs| read_event(rs) }
    end

    # #124 forward cursor: events with id strictly AFTER `since_id`, OLDEST-first, up to
    # `limit`. Mirrors ws_messages_after — the AI tails the feed exactly-once from a
    # monotonic high-water-mark (id is the never-reused AUTOINCREMENT key).
    def events_after(since_id : Int64, limit : Int32) : Array(EventRow)
      rows = [] of EventRow
      @db.query("SELECT #{EVENT_COLS} FROM events WHERE id > ? ORDER BY id ASC LIMIT ?",
        args: [since_id, limit.to_i64] of DB::Any) do |rs|
        rs.each { rows << read_event(rs) }
      end
      rows
    end

    # One page of `events_recent`, plus where the next one starts.
    #
    # `next_before` is NOT simply "the last row's id": a page can end because the LIMIT filled
    # OR because the scan window ran out with rows still below it, and the caller must resume
    # from the window edge in the second case or it would skip everything the window did not
    # reach. `nil` means the feed genuinely ends here — the only value that may be rendered as
    # "that's all of it", and the only one an empty page may be described with.
    # `window` is how many ids the scan actually READ — not how wide the bound was — so a caller
    # that has to explain an empty page can name what it looked at instead of implying it read
    # the whole feed, and a caller that ACCUMULATES it across pages gets a number that stays a
    # count of events rather than of window widths (see the derivation in `events_recent`).
    # `through` is the newest id the page answers for, a match or not: what a later call may
    # pass back as `seen`.
    record EventPage, rows : Array(EventRow), next_before : Int64?, window : Int32 = 0,
      through : Int64 = 0_i64

    # How far back one `events_recent` page may scan: the store's own retention cap.
    #
    # A bound is needed at all because nothing indexes `events` (see `recent_agent_actions`),
    # so a narrowing that matches nothing cannot short-circuit on the LIMIT and scans until it
    # runs out of table, on the fiber that paints the screen.
    #
    # The SIZE is the retention cap and not a hand-picked slice, and that is the whole design.
    # Measured on a full 50k-row feed, a filtered backwards scan that matches nothing answers in
    # ~0.9 ms — so a tighter window buys nothing (5_000 measured SLOWER, once its extra
    # MAX/MIN lookup is counted) and costs correctness: any match below the window renders as
    # "no events match", which is a lie about the operator's own project. At the retention cap
    # the bound cannot truncate a store that is being trimmed, and still bounds one that is over
    # the cap: `trim_events` now runs off EVENT inserts as well as flow ones
    # (`EVENTS_TRIM_INTERVAL`), so the overshoot is bounded by that cadence rather than
    # unbounded — but a db carrying rows from a build before that, or one trimmed by a peer
    # process while this one reads, can still hold more. There `next_before` says the scan
    # stopped short rather than reporting the end of the feed.
    private def event_scan_window : Int32
      @events_retention
    end

    # #124 feed, NEWEST-first and narrowed — the human mirror of `events_after`.
    #
    # That one is the AI's exactly-once forward cursor: oldest-first, unfiltered, with
    # `list_events` selecting `source`/`kind` in Crystal AFTER the page is fetched. That shape is
    # right for a watermark tail and wrong for a screenful — a `source:bindings` narrowing over a
    # feed of agent rows would hand the pane an empty page while the matches sit two pages down.
    # So every narrowing here goes into the WHERE, and the scan is bounded instead.
    #
    # `levels` is a SET, not a string, because the feed carries two spellings of one level. Every
    # producer writes "warn" now — `insert_event` normalizes the tray's `:warning` at the sink —
    # but the Sequencer wrote "warning" straight through until that landed, and rows already
    # stored cannot be respelled. A filter that matched one spelling would silently hide the
    # other, so this stays for as long as those rows can still be in a feed.
    #
    # `seen` is the caller's word that it already holds every match at or below that id under
    # this same narrowing, so only the ids above it are read. Rows are never edited and an id is
    # never reused, so the page is otherwise the one a full scan returns. The Activity tab polls
    # with it: a narrowing that matches little read all 50k rows (27 ms) on every tick.
    #
    # `payload: false` leaves every row's `payload` nil, for a caller that keeps many rows and
    # shows none of it.
    #
    # Does NOT rescue. `recent_agent_actions` degrades to `[]` because it garnishes a
    # notification that must go out either way; here the read IS the answer, so a swallowed
    # error would render as "no activity" — the operator's cue to stop looking.
    def events_recent(limit : Int32, before_id : Int64? = nil, *,
                      source : String? = nil, levels : Array(String)? = nil,
                      actor : String? = nil, query : String? = nil,
                      seen : Int64? = nil, payload : Bool = true) : EventPage
      limit = limit.clamp(1, 500)
      # Both ends of the primary key, in one index-served round trip: `anchor` opens the page
      # and `min_id` is what decides whether `next_before` names a real place or the end. Two
      # subqueries, because SQLite seeks only for a lone MIN or MAX: both in one SELECT scanned
      # the whole table.
      max_id, min_id = @db.query_one(
        "SELECT COALESCE((SELECT MAX(id) FROM events), 0), COALESCE((SELECT MIN(id) FROM events), 0)",
        as: {Int64, Int64})
      return EventPage.new([] of EventRow, nil) if max_id == 0
      anchor = before_id || max_id + 1
      floor = anchor - event_scan_window
      above = {floor, seen || floor}.max

      rows = [] of EventRow
      if above < anchor - 1
        conds, args = event_narrowing(anchor, above, source, levels, actor, query)
        args << limit.to_i64
        cols = payload ? EVENT_COLS : EVENT_COLS_NO_PAYLOAD
        @db.query("SELECT #{cols} FROM events WHERE #{conds.join(" AND ")} " \
                  "ORDER BY id DESC LIMIT ?", args: args) do |rs|
          rs.each { rows << read_event(rs) }
        end
      end
      # Filled the page → resume below its last row. Short page → the window, not the feed, is
      # what ran out, so resume at the window edge (`floor + 1`, since the scan was `id > floor`).
      nxt = rows.size == limit ? rows.last.id : floor + 1
      # The ids the scan actually READ, which is NOT the window whenever the page filled: SQLite
      # stops at the LIMIT, so nothing below the last row was ever looked at and `nxt` is where
      # the reading stopped. Crediting the whole window there overstates a full page by two
      # orders of magnitude, and `ProjectView#activity_load_more` ACCUMULATES this — a walk of a
      # 200k feed reported 43M ids read, for a sentence whose whole job is to name what the pane
      # looked at. Both bounds are EXCLUSIVE (`id > floor AND id < anchor`), so a page the window
      # cut short read floor+1 .. anchor-1 — one fewer id than `anchor - floor`.
      lowest_read = rows.size == limit ? nxt : {floor + 1, min_id}.max
      scanned = {anchor - lowest_read, 0}.max
      EventPage.new(rows, nxt <= min_id ? nil : nxt, scanned.to_i32, anchor - 1)
    end

    # The WHERE clause `events_recent` scans under, as `{conditions, args}`. Every narrowing the
    # pane offers goes into SQL rather than being selected out of a fetched page: filtering
    # afterwards (which is right for `list_events`' forward cursor) would hand a screenful-sized
    # page back empty while the matches sat two pages down.
    private def event_narrowing(anchor : Int64, floor : Int64, source : String?,
                                levels : Array(String)?, actor : String?,
                                query : String?) : {Array(String), Array(DB::Any)}
      conds = ["id < ?", "id > ?"]
      args = [anchor, floor] of DB::Any
      if source && !source.empty?
        conds << "source = ?"
        args << source
      end
      if levels && !levels.empty?
        conds << "level IN (#{Array.new(levels.size, "?").join(',')})"
        levels.each { |l| args << l }
      end
      if actor && !actor.empty?
        conds << "actor = ?"
        args << actor
      end
      if query && !query.empty?
        # The same predicate History's `msg:`/`host:` compile to, over the text a row is
        # identified by. `payload` is deliberately out: it duplicates the tool name the
        # message already names, and including it would make an `agent` needle match every row.
        # `actor` and `actor_label` join with COALESCE: both are nullable, and SQLite's `||`
        # makes the whole concatenation NULL if any operand is, which would drop every
        # unlabeled row from a text search that has nothing to do with the actor. The label
        # is the client name the detail band shows (`claude-code pid 4242`); the row chip
        # only has room for the surface word, so `/` is the way to find one client.
        cond, qargs = QL.contains_cond(
          "source || ' ' || kind || ' ' || message || ' ' || " \
          "COALESCE(actor, '') || ' ' || COALESCE(actor_label, '')", query)
        conds << cond
        qargs.each { |a| args << a }
      end
      {conds, args}
    end

    # The agent actions the feed recorded in the last `since_micros`, NEWEST-first.
    #
    # A separate read from `events_after` on purpose. That one is the AI's exactly-once forward
    # cursor and is OLDEST-first, which is the wrong end entirely for "did an agent just do this?":
    # an agent that sent three hundred requests before its rule edit would fill any bounded
    # oldest-first page with the sends and never reach the edit. Here the question is only ever
    # about the recent tail, so there is no watermark to keep and nothing to skip past.
    #
    # Success only. `log_agent_action` records REFUSED calls too (level "warn", "… failed (…)"),
    # and a failed call changed nothing — crediting an agent for it would name the wrong author
    # for a change some other peer actually made.
    def recent_agent_actions(since_micros : Int64, limit : Int32) : Array(EventRow)
      rows = [] of EventRow
      # The id floor is not redundant with the LIMIT. Nothing indexes `events`, so on a project
      # with no agent rows at all — every `gori run …`-driven session — the LIMIT can never be
      # satisfied and SQLite walks all EVENTS_RETENTION (50k) rows before answering "none", on the
      # fiber that paints the screen. The floor caps that at a fixed slice of the tail, which is
      # still orders of magnitude more events than ATTRIBUTION_WINDOW can contain.
      @db.query("SELECT #{EVENT_COLS} FROM events WHERE kind = 'agent_action' AND level = 'info' " \
                "AND created_at >= ? AND id > (SELECT COALESCE(MAX(id), 0) - 5000 FROM events) " \
                "ORDER BY id DESC LIMIT ?",
        args: [since_micros, limit.to_i64] of DB::Any) do |rs|
        rs.each { rows << read_event(rs) }
      end
      rows
    rescue DB::Error | SQLite3::Exception
      # Attribution is a garnish on a notification: an unreadable feed means the line goes out
      # saying "another session", never that it does not go out.
      [] of EventRow
    end

    # One flow's REQUEST head bytes and nothing else. `get_flow` would materialize both body
    # BLOBs alongside it — a 40 MB response read and discarded — and the row projection carries
    # no head at all, so a caller that wants the request's HEADERS for a list of rows
    # (including History's oversized heads) needs neither body.
    # nil when there is no such flow; the column itself is NOT NULL.
    def request_head(id : Int64) : Bytes?
      @db.query("SELECT request_head FROM flows WHERE id = ?", id) do |rs|
        return rs.read(Bytes) if rs.move_next
      end
      nil
    end

    # One flow's REQUEST head and body, without the response: what a reader of request inputs
    # alone needs (`ParamInventory.seed_names`), where `get_flow` would also materialize the
    # response body BLOB only to drop it. nil when there is no such flow.
    def request_parts(id : Int64) : {Bytes, Bytes?}?
      @db.query("SELECT request_head, request_body FROM flows WHERE id = ?", id) do |rs|
        return {rs.read(Bytes), rs.read(Bytes?)} if rs.move_next
      end
      nil
    end

    # A paged request also needs to know whether capture stopped early.
    # Read that flag with the bytes so a later update cannot mix two rows.
    def request_parts_with_truncation(id : Int64) : {Bytes, Bytes?, Bool}?
      @db.query_one?("SELECT request_head, request_body, request_body_truncated FROM flows WHERE id = ?", id) do |rs|
        {rs.read(Bytes), rs.read(Bytes?), rs.read(Int64) != 0}
      end
    end

    # The RESPONSE side's mirror of `request_parts`: head, body and the capture-truncation flag,
    # without the request BLOBs — what a pager over one response body needs on every page,
    # where `get_flow` would also materialize the request body only to drop it. The outer nil
    # is "no such flow"; a flow with no response yet has a nil head and body.
    def response_parts(id : Int64) : {Bytes?, Bytes?, Bool}?
      parts = nil.as({Bytes?, Bytes?, Bool, Bool}?)
      @db.query("SELECT response_head, response_body, response_body_truncated, state = ? FROM flows WHERE id = ?",
        FlowState::Pending.value, id) do |rs|
        parts = {rs.read(Bytes?), rs.read(Bytes?), rs.read(Int64) != 0, rs.read(Int64) != 0} if rs.move_next
      end
      head, body, truncated, pending = parts || return nil
      # A still-open event stream pages what `get_flow` shows (see `with_live_body`).
      body = Store.live_body(@db, id) if body.nil? && pending
      {head, body, truncated}
    end

    # Single-row projection, e.g. to refresh a row after an :inserted/:updated
    # event without re-reading the whole page.
    def flow_row(id : Int64) : FlowRow?
      @db.query("#{SELECT_ROW} WHERE id = ?", id) do |rs|
        return read_row(rs) if rs.move_next
      end
      nil
    end

    # A length-only read for a private summary. Do not materialise either
    # message just to count a stored BLOB. NULL also covers a vanished row.
    def stored_response_body_size(id : Int64, created_at : Int64) : Int64?
      @db.query_one?("SELECT length(response_body) FROM flows WHERE id = ? AND created_at = ?", id, created_at, as: Int64?)
    end

    # The same projection for a NAMED SET of ids, in one round trip — the read behind MCP
    # `list_history{ids}`, which hands back the rows an operator marked in the TUI (#1091).
    #
    # Unordered, and deliberately uncapped: the caller's list IS the bound (the id-scoped
    # `ids_matching` above documents the same contract), and the caller is the one that knows
    # what order to put them back in — for a marked set that is the order the operator's own
    # screen showed, which no `ORDER BY` here could reproduce.
    def flow_rows(ids : Array(Int64)) : Array(FlowRow)
      rows = [] of FlowRow
      return rows if ids.empty?
      args = ids.map(&.as(DB::Any))
      placeholders = Array.new(ids.size, "?").join(',')
      # INDEXED BY for `ranked_sql`'s reason.
      @db.query("#{SELECT_ROW} INDEXED BY idx_flows_list WHERE id IN (#{placeholders})", args: args) do |rs|
        rs.each { rows << read_row(rs) }
      end
      rows
    end

    # The state of each of `ids` that still exists, for a caller polling flows that may have
    # finished: one statement for up to ID_CHUNK of them.
    def flow_states(ids : Array(Int64)) : Hash(Int64, FlowState)
      states = Hash(Int64, FlowState).new(initial_capacity: ids.size)
      return states if ids.empty?
      @db.query("SELECT id, state FROM flows WHERE id IN (#{placeholders(ids.size)})",
        args: ids) do |rs|
        rs.each { states[rs.read(Int64)] = FlowState.new(rs.read(Int32)) }
      end
      states
    end

    # A representative flow id for a (host, method, target) Sitemap node — prefers a
    # completed flow (one with a response), newest first. Used by the Sitemap "Open flow" /
    # "Send to Repeater" / "Send to Sequencer" / "Discover here" actions, whose node carries
    # no flow id (it's a distinct-tuple aggregate).
    #
    # `target` arrives NORMALIZED: `Sitemap.build` runs every `flows.target` through
    # `Sitemap.normalize_path` before stamping it on a node, so an absolute-form capture
    # ("http://h:19501/crtest") becomes the bare path ("/crtest"). The column it is compared
    # against is not normalized, and this used to be a bare `target = ?` — so the two agreed
    # only when the capture happened to store origin-form: HTTPS (inside a CONNECT tunnel)
    # or a request gori itself rewrote. A proxy client sends ABSOLUTE-form for plaintext
    # HTTP, so every ordinary `http://` capture was unreachable from the tree that was
    # displaying it, and the refusal blamed the operator ("capture it" — it was captured).
    #
    # Two statements rather than one normalizing predicate, because normalizing in SQL means
    # a `LIKE '%…'` that no index can serve and that matches on a bare suffix ("/panel"
    # would resolve "/admin/panel"). The exact match stays the fast path and is served by
    # `idx_flows_sitemap`; only when it misses does the fallback scan this host+method's
    # ABSOLUTE-form rows and compare through the very function that built the tree — one
    # definition of "same endpoint", used by both sides.
    #
    # The tree also drops a trailing slash (`Sitemap.node_path`), so a capture of `/blog/` is the
    # node `/blog`. That is the one other spelling an origin-form row can have, and a second
    # index seek finds it.
    #
    # `scheme`/`port` pin the lookup to one ORIGIN — a Sitemap root is one (#1371), and without
    # them `/x` under `http://h:19022` resolved to whichever of `:19021`/`:19022`/`https:8443`
    # answered it last. Both default to nil (any), for a caller holding only a host. They are
    # equality predicates on `idx_flows_sitemap`'s own columns (host, target, method, scheme,
    # port, …), so the fast path stays one index seek.
    def representative_flow_id(host : String, method : String, target : String,
                               scheme : String? = nil, port : Int32? = nil) : Int64?
      origin_sql, origin_args = origin_predicate(scheme, port)
      path, mark, query = target.partition('?')
      @db.query("SELECT id FROM flows WHERE host = ? AND method = ? AND target IN (?, ?)#{origin_sql} " \
                "ORDER BY (status IS NOT NULL) DESC, target = ? DESC, id DESC LIMIT 1",
        args: [host, method, target, "#{path}/#{mark}#{query}"] of DB::Any + origin_args + [target] of DB::Any) do |rs|
        return rs.read(Int64) if rs.move_next
      end
      # Capped like its sibling `flow_id_for_url` (URL_LOOKUP_SCAN_CAP), which was capped and
      # this was not. It normalises each row in Crystal until one matches, so on a
      # plaintext-HTTP-heavy host — where absolute-form targets are the norm — it walked every
      # row that host ever produced, on the TUI fiber, for a keypress. The ORDER BY puts
      # answered flows and the newest first, so the representative is in the first handful if
      # it is anywhere; scanning past that was finding nothing, slowly.
      node = Sitemap.node_path(target)
      @db.query("SELECT id, target FROM flows WHERE host = ? AND method = ? AND instr(target, '://') > 0#{origin_sql} " \
                "ORDER BY (status IS NOT NULL) DESC, id DESC LIMIT #{URL_LOOKUP_SCAN_CAP}",
        args: [host, method] of DB::Any + origin_args) do |rs|
        rs.each do
          id = rs.read(Int64)
          return id if Sitemap.node_path(rs.read(String)) == node
        end
      end
      nil
    end

    # ` AND scheme = ? AND port = ?` (either half only when given) and its arguments.
    private def origin_predicate(scheme : String?, port : Int32?) : {String, Array(DB::Any)}
      sql = ""
      args = [] of DB::Any
      if scheme
        sql += " AND scheme = ?"
        args << scheme
      end
      if port
        sql += " AND port = ?"
        args << port
      end
      {sql, args}
    end

    # How many same-(host, target) rows the URL lookup below RETURNS. A URL polled every few
    # seconds leaves tens of thousands of them, and this runs inline on the TUI's fiber
    # (AGENTS.md §3) — the ordering puts the answer at the head, so the tail is rows that would
    # lose the ranking anyway.
    #
    # It bounds what crosses into Crystal, NOT what SQLite touches: `LIMIT` is applied after
    # `ORDER BY`, and the ranking is over expressions no index covers, so the engine still sorts
    # every matching row before handing back the first 256. What keeps THAT set small is the
    # WHERE clause — `host` rides `idx_flows_sitemap`'s leading column and the `target` equality
    # narrows it to one endpoint — plus the fact that this fires on a keypress, not on a frame.
    # Making the cap cover the scan would mean `LIMIT`ing before the sort and doing the ranking
    # in Crystal over an arbitrary 256 rows, which is exactly what the ORDER BY exists to
    # prevent (see the method note below on why the method is the first key).
    URL_LOOKUP_SCAN_CAP = 256

    # The captured flow an absolute URL came from — a REVERSE match against `FlowRow#url`, for
    # a surface that holds the URL as a bare string and nothing else. A Probe issue's AFFECTED
    # list is the one: `upsert_probe_issue` accumulates `Detection#url` into a JSON array and
    # keeps no per-URL flow id, so the URLs outlive every id that could have pointed back at a
    # row. Storing the id beside each URL would make this exact and is the better shape; it
    # needs a `probe_issues` migration and a second array kept index-aligned across the store,
    # the headless `Probe::Group` fold and both export surfaces, so it is not this change.
    #
    # `host` narrows the scan to `idx_flows_sitemap`'s leading column, and the caller always
    # has it — a probe issue group is keyed by (code, host), so every URL on its list is on
    # that host. The `target` predicate covers both capture shapes at once (absolute-form rows
    # store the whole URL, origin-form rows store the bare path), and the survivors are then
    # re-derived through `FlowRow.url_of` rather than trusted: `/x` captured on http:8080 and
    # on https:443 share a target and mean two different URLs, and only the full rebuild —
    # default port, IPv6 brackets and all — tells them apart.
    #
    # THE METHOD IS THE FIRST SORT KEY, and it is why `prefer_method` exists. A URL is not an
    # endpoint: `GET /v1/me` and `POST /v1/me` are one (host, target) pair and two exchanges,
    # and a finding that fired on one must not open the other — `representative_flow_id` keys
    # on the method for exactly this reason, and a probe group records none, so the caller
    # passes the method of the sample flow that produced the finding. Response-bearing and
    # newest break the remaining ties, as they do one screen up: opening a finding onto an
    # aborted request shows nothing of what the finding is about.
    #
    # A `Probe::Proof` flow is passed over while any other matches: a header-borne probe leaves
    # the URL alone, so the newest flow at a URL can be gori's own payload for another finding.
    # Its `source` is read per match, not in the scan, because that column sits past the bodies.
    def flow_id_for_url(url : String, host : String, prefer_method : String? = nil) : Int64?
      matches = [] of Int64
      @db.query("SELECT id, scheme, host, port, target FROM flows WHERE host = ? AND (target = ? OR target = ?) " \
                "ORDER BY (method = ?) DESC, (status IS NOT NULL) DESC, id DESC LIMIT ?",
        host, url, Url.origin_path(url), prefer_method || "", URL_LOOKUP_SCAN_CAP) do |rs|
        rs.each do
          id = rs.read(Int64)
          scheme, h, port, target = rs.read(String), rs.read(String), rs.read(Int32), rs.read(String)
          matches << id if FlowRow.url_of(scheme, h, port, target) == url
        end
      end
      matches.find { |id| !probe_proof_flow?(id) } || matches.first?
    rescue ex
      # Degrade to "not found" (the live TUI must never crash the render loop) but LEAVE A
      # TRACE, the way `Store#search` does 90 lines up. The caller turns nil into "no captured
      # flow for that URL" — a positive claim about a specific URL — so a busy or corrupt DB
      # answering silently would send the operator hunting for a retention setting.
      ::Log.warn { "flow_id_for_url failed: #{ex.message}" }
      nil
    end

    private def probe_proof_flow?(id : Int64) : Bool
      !@db.query_one?("SELECT 1 FROM flows WHERE id = ? AND source = ?", id,
        FlowSource::Kind::Probe.token, as: Int64).nil?
    end

    # `side` as its peer sent it before the operator edited it at Intercept — the client's request
    # (#1378, V44) or the origin's response (V54), whole — or nil when that side was not edited
    # there (`FlowRow#intercept_edited?(side)`). The flow's own head and body are what went on.
    def intercept_original(flow_id : Int64, side : RuleTarget = RuleTarget::Request) : Bytes?
      if side.request?
        @db.query_one?("SELECT request FROM intercept_originals WHERE flow_id = ?", flow_id, as: Bytes)
      else
        @db.query_one?("SELECT response FROM intercept_response_originals WHERE flow_id = ?", flow_id, as: Bytes)
      end
    end

    # What Match&Replace replaced on `side` of this flow (V49): the side's head as it arrived and,
    # when a body rule changed it, its body (nil = the stored body is the original). nil when no
    # rule changed that side's bytes, or the original is kept elsewhere (an Intercept edit, V44).
    def rewrite_original(flow_id : Int64, side : RuleTarget) : {Bytes, Bytes?}?
      @db.query_one?("SELECT head, body FROM rewrite_originals WHERE flow_id = ? AND side = ?",
        flow_id, side.label, as: {Bytes, Bytes?})
    end

    # The sides a Match&Replace rule changed on this flow (V49), request first; empty when none
    # did. A primary-key range read, for the detail surfaces that point at a side's original.
    def rule_hit_sides(flow_id : Int64) : Array(RuleTarget)
      labels = @db.query_all("SELECT DISTINCT side FROM flow_rule_hits WHERE flow_id = ?", flow_id, as: String)
      RuleTarget.values.select { |side| labels.includes?(side.label) }
    end

    # The interim 1xx responses the origin sent before this flow's final one (V45), in wire
    # order, or nil when it sent none. A primary-key range read, asked only by the surfaces
    # that show a flow's detail — `get_flow` itself stays one row.
    def interims(flow_id : Int64) : Interims?
      heads = [] of Interims::Head
      omitted = 0
      @db.query("SELECT status, head, relayed, omitted FROM flow_interims WHERE flow_id = ? ORDER BY seq", flow_id) do |rs|
        rs.each do
          heads << Interims::Head.new(rs.read(Int64).to_i32, rs.read(Bytes), rs.read(Int64) != 0)
          omitted = rs.read(Int64).to_i32
        end
      end
      heads.empty? ? nil : Interims.new(heads, omitted)
    end

    record HistoryDetailInfo, frozen : Int32, interims : Bool, messages : Bool

    # History opens ordinary details much more often than it finds a log.
    # Check for optional rows alongside the evidence badge in one snapshot.
    def history_detail_info(id : Int64) : HistoryDetailInfo
      frozen, interims, messages = @db.query_one(<<-SQL, id, as: {Int64, Int64, Int64})
        SELECT (SELECT COUNT(*) FROM issue_evidence WHERE source_kind = 'flow' AND source_id = ?1),
               EXISTS(SELECT 1 FROM flow_interims WHERE flow_id = ?1),
               EXISTS(SELECT 1 FROM ws_messages WHERE flow_id = ?1)
        SQL
      HistoryDetailInfo.new(frozen.to_i, interims != 0, messages != 0)
    end

    # Full detail incl. raw BLOBs (the truth) for the detail view.
    # `body_max`, when set, caps request/response body BLOBs via SQLite `substr`
    # (byte-oriented on BLOBs) so list-preview paths never pull multi-MiB bodies
    # that they would immediately re-truncate. Heads stay whole (small). Pass
    # `body_max + 1` when the caller wants to detect "was larger than cap".
    # `response_body_max` caps the response's apart, for a caller that reads one side.
    def get_flow(id : Int64, *, body_max : Int32? = nil, response_body_max : Int32? = body_max) : FlowDetail?
      args = [] of DB::Any
      request_body = capped_body("request_body", body_max, args)
      response_body = capped_body("response_body", response_body_max, args)
      with_event_times(with_live_body(flow_detail(id, request_body, response_body, args), response_body_max))
    end

    # A cap of 0 names no body column outside `IS NULL`, which SQLite answers from the row
    # header: `substr(body, 1, 0)` loads the whole BLOB to return none of it.
    private def capped_body(column : String, max : Int32?, args : Array(DB::Any)) : String
      return column if max.nil?
      return "CASE WHEN #{column} IS NULL THEN NULL ELSE X'' END" if max == 0
      args << max
      "CASE WHEN #{column} IS NULL THEN NULL ELSE substr(#{column}, 1, ?) END"
    end

    # `get_flow` for a Probe scan: the same row, but the RESPONSE body of an image, audio, video or
    # font longer than `media_max` comes back cut to it. A scan reads that much of a binary body and
    # no more, and reading a 200 KB image whole cost 57µs to scan it for 2µs (17µs cut). Cut only
    # where a prefix is the whole answer: SVG is text and `+json` is parsed further in, and a body
    # under a content or transfer coding has to be decoded, so those are read whole. The request
    # body always is.
    def get_flow_for_scan(id : Int64, media_max : Int32) : FlowDetail?
      detail = flow_detail(id, "request_body", <<-SQL, [media_max, media_max] of DB::Any)
        CASE WHEN length(response_body) > ? AND #{BINARY_MEDIA_SQL}
             THEN substr(response_body, 1, ?) ELSE response_body END
        SQL
      return with_client_request(get_flow(id)) if detail && cut_under_coding?(detail, media_max)
      with_client_request(with_event_times(with_live_body(detail, nil)))
    end

    # What the client had sent, for the passive rules that ask what the application does
    # (`Passive::Context#app`). An Intercept edit keeps its original elsewhere, and such a flow is not
    # one of the application's own.
    private def with_client_request(detail : FlowDetail?) : FlowDetail?
      return detail unless detail && detail.row.rewritten? && !detail.row.intercept_edited_request?
      detail.client_request = rewrite_original(detail.row.id, RuleTarget::Request)
      detail
    end

    # A subset of the types Probe calls binary (`Passive::Context#binary_media?`): one it leaves
    # out is only read whole.
    private BINARY_MEDIA_SQL = "(content_type LIKE 'image/%' OR content_type LIKE 'audio/%' OR " \
                               "content_type LIKE 'video/%' OR content_type LIKE 'font/%') AND " \
                               "content_type NOT LIKE '%svg%' AND content_type NOT LIKE '%json%'"

    # `ContentDecode`'s own first test, so a body it would decode is never handed over cut.
    private def cut_under_coding?(detail : FlowDetail, max : Int32) : Bool
      return false unless detail.response_body.try(&.size) == max
      head = detail.response_head || return false
      Proxy::Codec::ContentDecode.head_has_encoding?(head)
    end

    # The flow's full row, its bodies selected by the two SQL expressions, whose arguments are
    # `args` in order.
    private def flow_detail(id : Int64, request_body : String, response_body : String, args : Array(DB::Any)) : FlowDetail?
      args << id
      @db.query(<<-SQL, args: args) do |rs|
        SELECT id, created_at, scheme, method, host, port, target, status,
               request_size, response_size, state, duration_us, content_type,
               short_circuited, advisory, request_content_type, connect_protocol,
               source, source_surface, source_ref, #{INTERCEPT_EDITED}, #{RULE_HITS}, #{CLIENT_TAG},
               http_version, request_head, #{request_body}, response_head, #{response_body},
               h2_conn_id, h2_stream_id, request_body_truncated, response_body_truncated, error,
               ttfb_us, sni
        FROM flows WHERE id = ?
        SQL
        return read_flow_detail(rs)
      end
    end

    # An event stream's arrival times (#1631), on every `get_flow` reader as the live body is.
    # Only for an event-stream row, so every other flow pays no read.
    private def with_event_times(detail : FlowDetail?) : FlowDetail?
      return detail unless detail && Sse.sse?(detail.row.content_type)
      detail.event_times = event_times(detail.row.id)
      detail
    end

    # When each event of `flow_id`'s event stream arrived, in µs from its head, or nil when none
    # were recorded. Stopped at the first gap, as `live_body` is: a rolled-back writer batch
    # takes its appends with it, and the times after a hole would be paired with the wrong events.
    def event_times(flow_id : Int64) : Array(Int64)?
      times = [] of Int64
      @db.query_each("SELECT first, times FROM flow_event_times WHERE flow_id = ? ORDER BY first", flow_id) do |rs|
        break unless rs.read(Int64) == times.size
        Sse::Arrivals.unpack(rs.read(Bytes), times)
      end
      times.empty? ? nil : times
    end

    # How many events an open event stream has delivered so far (#1631), for History's row: the
    # last append's first index plus its times. nil when none were recorded.
    def live_event_count(flow_id : Int64) : Int32?
      @db.query_each("SELECT first + length(times) / 8 FROM flow_event_times WHERE flow_id = ? " \
                     "ORDER BY first DESC LIMIT 1", flow_id) do |rs|
        return rs.read(Int64).to_i32!
      end
      nil
    end

    # An event stream the proxy is still relaying has no `response_body` yet: its bytes so far
    # are in `flow_live_chunks` (V50, #1631), and every `get_flow` reader — History's detail and
    # EVENTS pane, MCP `get_flow`, `gori run history show` — sees them here. QL reads the
    # column, so it sees the body only once the stream closes.
    private def with_live_body(detail : FlowDetail?, body_max : Int32?) : FlowDetail?
      return detail unless detail && detail.row.state.pending? && detail.response_body.nil?
      body = Store.live_body(@db, detail.row.id, body_max) || return detail
      FlowDetail.new(detail.row, detail.http_version, detail.request_head, detail.request_body,
        detail.response_head, body, detail.h2_conn_id, detail.h2_stream_id,
        detail.request_body_truncated?, detail.response_body_truncated?, detail.error, detail.sni)
    end

    # The live chunks of `flow_id` joined in offset order, at most `max` bytes, or nil when it
    # has none. Read only up to `max` (the History preview asks every poll of a Pending flow),
    # and stopped at the first gap: a rolled-back writer batch takes its appends with it while
    # the proxy's offset has moved on, and joining across that hole would splice two runs of the
    # stream together as if nothing came between them.
    protected def self.live_body(db : DB::Database | DB::Connection, flow_id : Int64, max : Int32? = nil) : Bytes?
      io = IO::Memory.new
      limit = (max || Int32::MAX).to_i64
      # Cut a chunk that crosses the preview limit before the SQLite driver copies its BLOB.
      chunk = max ? "CASE WHEN LENGTH(bytes) > ?2 - off THEN substr(bytes, 1, ?2 - off) ELSE bytes END" : "bytes"
      db.query_each("SELECT off, #{chunk} FROM flow_live_chunks WHERE flow_id = ?1 AND off < ?2 ORDER BY off",
        flow_id, limit) do |rs|
        break unless rs.read(Int64) == io.size
        io.write(rs.read(Bytes))
        break if io.size >= limit
      end
      return nil if io.empty?
      body = io.to_slice
      body.size > limit ? body[0, limit] : body
    end

    private def read_flow_detail(rs : DB::ResultSet) : FlowDetail?
      return nil unless rs.move_next
      row = read_row(rs)
      http_version = rs.read(String)
      req_head = rs.read(Bytes)
      req_body = rs.read(Bytes?)
      resp_head = rs.read(Bytes?)
      resp_body = rs.read(Bytes?)
      h2_conn = rs.read(Int64?)
      h2_stream = rs.read(Int64?)
      req_trunc = rs.read(Int64) != 0
      resp_trunc = rs.read(Int64) != 0
      err = rs.read(String?)
      ttfb_us = rs.read(Int64?)
      sni = rs.read(String?)
      row = row.with_late_columns(ttfb_us, row.state.error? || row.state.aborted? ? err : nil)
      FlowDetail.new(row, http_version, req_head, req_body, resp_head, resp_body,
        h2_conn, h2_stream, req_trunc, resp_trunc, err, sni)
    end

    # Does this project predate provenance recording (schema V17)?
    #
    # Answered from the OLDEST flow rather than by counting NULLs, and that is the whole trick:
    # `flows.source` carries no index, so `WHERE source IS NULL` would full-scan a project that
    # has none — the common case, and the one asked on every empty-list render. Sourceless rows
    # are by construction the oldest ones (nothing after the migration writes a NULL), so a
    # single rowid seek answers it.
    #
    # Imprecise in exactly one direction, deliberately: delete every pre-upgrade flow and this
    # goes false, which is correct — the caveat no longer applies to anything on screen.
    def pre_provenance_flows? : Bool
      @db.query_one?("SELECT source IS NULL FROM flows ORDER BY id ASC LIMIT 1", as: Int64) == 1
    rescue
      false
    end

    # How many flows an earlier import stamped `source_ref = ref` — the basename of the file it
    # read (`Import::Provenance`). `Import` asks before writing, so re-importing the same HAR
    # can say it duplicated rows instead of doubling History silently.
    #
    # Neither column is indexed on its own, but both sit in `idx_flows_list` (V37), so this is
    # a scan of that covering index — about 121 bytes a flow — and never a walk of the `flows`
    # rows, whose late columns hide behind their bodies' overflow chains
    # (spec/store/list_index_spec.cr pins the plan). 0 on a read error: the answer only ever
    # adds a warning, so failing to ask must not fail the import.
    IMPORT_REF_COUNT_SQL = "SELECT COUNT(*) FROM flows WHERE source = ? AND source_ref = ?"

    def import_ref_count(ref : String) : Int64
      @db.query_one(IMPORT_REF_COUNT_SQL, FlowSource::Kind::Import.token, ref, as: Int64)
    rescue DB::Error | SQLite3::Exception
      0_i64
    end

    def count : Int64
      # Degrade like `data_version` rather than raise: this is a POLL reader (the Project
      # tab's periodic refresh, MCP `get_context`/`list_projects`), so a transient
      # SQLITE_BUSY under a checkpoint would otherwise burn the TUI's tick-error budget and
      # void the MCP response instead of showing a stale number for one tick.
      count? || 0_i64
    end

    # The same count, nil when the read failed — for the callers that GATE a write on it.
    # `clear_flows` on every surface prints and refuses on this number, and a 0 stood in for
    # "busy" there: `gori run history clear` told the operator it refused to delete 0 flows
    # (inviting the --yes that would empty the project) or reported "Deleted 0 flows" after
    # doing exactly that, and the TUI's ⇧X read it as nothing to clear and said nothing.
    def count? : Int64?
      @db.scalar("SELECT COUNT(*) FROM flows").as(Int64)
    rescue
      nil
    end

    # How many flows this project holds past the retention cap this store was opened with, for
    # the surface that opened it to say at open: the sweep removes them a chunk at a time as
    # capture adds new flows (`prune`), and otherwise says so only in gori.log. 0 with no cap
    # (no count is run then) and on a read error — the answer only adds a notice.
    def flows_over_retention : Int64
      return 0_i64 if @retention_flows <= 0
      Math.max(count - @retention_flows, 0_i64)
    end

    # Hard-delete one History flow and its captured dependents (WS messages, search index row,
    # entity_links that pointed at it, detached references, and its h2 frame log when no sibling
    # flow still shares the connection). Writer-fiber only so it races cleanly with live capture.
    # `exec_task_ok`, for `delete_flows`' reason below: a DELETE reports nothing through
    # last_insert_rowid, so a batch rolled back by an unrelated co-submitted write is
    # indistinguishable from success — and the CLI printed "Flow #N deleted." / MCP returned
    # `{"deleted": true}` with the row still there. The batch form got this and the singular
    # did not. Returns whether the delete actually committed.
    def delete_flow(id : Int64) : Bool
      exec_task_ok(->(c : DB::Connection) {
        delete_flow_set(c, [id])
        nil
      }, flows: true)
    end

    # Batch form of delete_flow — the History list's multi-select delete (#442). ONE
    # exec_task_ok, so 20 marked flows cost one transaction and one fsync instead of 20
    # (P6 — never stall the data path). Same cascade, so a batch of one is byte-identical to
    # delete_flow.
    #
    # SET-wise per ID_CHUNK, not per id: most of the columns `detach_flow_refs` nulls are
    # unindexed (`events` up to EVENTS_RETENTION rows, `probe_issues` unbounded), so a per-id
    # cascade was ~11 full scans PER FLOW while capture queued behind the writer — measured
    # ~0.9 s for a 500-flow delete against 50k events + 20k probe findings, now one scan per
    # table per chunk (bench/delete_flows_bench.cr).
    #
    # exec_task_OK, not exec_task: a DELETE reports nothing through last_insert_rowid, so a
    # batch rolled back by an unrelated co-submitted write (the writer loop batches ops into one
    # transaction) would be indistinguishable from success — and the caller would drop the marks
    # that identified those rows while every one of them reappeared in the list. Returns whether
    # the delete actually committed.
    def delete_flows(ids : Array(Int64)) : Bool
      return true if ids.empty?
      exec_task_ok(->(c : DB::Connection) {
        ids.each_slice(ID_CHUNK) { |slice| delete_flow_set(c, slice) }
        nil
      }, flows: true)
    end

    # Wipe every captured History flow in this project (and their WS/index/h2 logs, flow
    # entity_links and the JS references derived from their bodies). Repeater-owned WS rows (repeater_id set) and workbench sessions
    # are left intact, and so are `sitemap_tags`: a tag is the OPERATOR'S memo on a path, in
    # the same class as a note or an issue, and `history clear` clears captured traffic rather
    # than the operator's own annotations. It is keyed by `(host, path)` and not by a flow id,
    # so it survives correctly and re-attaches if that path is captured again — it is simply
    # unreachable from the Sitemap tree meanwhile, and `sitemap tag --list` is where to find
    # it. Spelled out because this list is what a reader checks, and tags were the one spared
    # table it did not name.
    # Returns whether the wipe committed; see `delete_flow`. A rolled-back clear reported as
    # done is the worst of the three, because the operator moves on believing the project is
    # empty.
    def clear_flows : Bool
      exec_task_ok(->(c : DB::Connection) {
        keep_captured_refs(c, nil)
        # Captured WS only — WebSocket-Repeater output is keyed by repeater_id.
        c.exec("DELETE FROM ws_messages WHERE repeater_id IS NULL")
        c.exec("DELETE FROM body_signatures")
        c.exec("DELETE FROM entity_links WHERE ref_kind = 'flow'")
        detach_flow_refs(c, nil)
        c.exec("DELETE FROM js_refs")
        c.exec("DELETE FROM js_ref_scans")
        c.exec("DELETE FROM page_routes")
        c.exec("DELETE FROM intercept_originals")
        c.exec("DELETE FROM intercept_response_originals")
        c.exec("DELETE FROM flow_clients")
        c.exec("DELETE FROM flow_interims")
        c.exec("DELETE FROM flow_live_chunks")
        c.exec("DELETE FROM flow_event_times")
        c.exec("DELETE FROM flow_rule_hits")
        c.exec("DELETE FROM rewrite_originals")
        c.exec("DELETE FROM flows")
        c.exec("DELETE FROM h2_frames")
        # The `h2_connections` rows stay, as they do on an explicit delete (`delete_flow_set`):
        # a browser's h2 connections outlive the clear and keep logging, and before V39 (no
        # AUTOINCREMENT) the table emptied here handed the next connection id 1, which shared its
        # frame log with the still-open one. The retention sweep's activity-gated reap drops each
        # row once its connection goes quiet.
        nil
      }, flows: true)
    end

    # Cascade for a set of flow ids, at most ID_CHUNK of them (writer connection). Shared by
    # delete_flow and delete_flows. Every statement is keyed by the whole set, so the end state
    # is the one the old per-id loop reached — including the h2 reclaim below, which only ever
    # asks whether any SURVIVING flow still names the connection.
    private def delete_flow_set(conn : DB::Connection, ids : Array(Int64)) : Nil
      marks = Array.new(ids.size, "?").join(", ")
      args = ids.map(&.as(DB::Any))
      keep_captured_refs(conn, ids)
      conn.exec("DELETE FROM ws_messages WHERE flow_id IN (#{marks}) AND repeater_id IS NULL", args: args)
      conn.exec("DELETE FROM body_signatures WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM entity_links WHERE ref_kind = 'flow' AND ref_id IN (#{marks})", args: args)
      detach_flow_refs(conn, ids)
      conn.exec("DELETE FROM js_refs WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM js_ref_scans WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM intercept_originals WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM intercept_response_originals WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM flow_clients WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM flow_interims WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM flow_live_chunks WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM flow_event_times WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM flow_rule_hits WHERE flow_id IN (#{marks})", args: args)
      conn.exec("DELETE FROM rewrite_originals WHERE flow_id IN (#{marks})", args: args)
      # The h2 frame log (often the flow's bulk bytes) — capture the conns BEFORE deleting
      # the flow rows so we can reclaim each one this set was the last user of.
      h2_conns = [] of Int64
      conn.query("SELECT DISTINCT h2_conn_id FROM flows WHERE id IN (#{marks}) AND h2_conn_id IS NOT NULL",
        args: args) do |rs|
        rs.each { h2_conns << rs.read(Int64) }
      end
      conn.exec("DELETE FROM flows WHERE id IN (#{marks})", args: args)
      # An HTTP/2 connection multiplexes many flows/streams, so only drop its log once NO
      # surviving flow still references it. The retention prune's activity gate would keep
      # a recent flow's log unreclaimed until later captures advance the floor, so an
      # explicit user delete reclaims the frames directly here (no activity gate — this flow
      # is gone).
      #
      # The `h2_connections` row itself stays, for the retention sweep's activity-gated reap.
      # The connection may still be open and logging, and before V39 (no AUTOINCREMENT) dropping
      # the row here let the next connection reuse its id and inherit every frame (and flow) the
      # live one wrote afterwards.
      #
      # `NOT EXISTS` is a seek on idx_flows_h2_conn; the `? NOT IN (SELECT h2_conn_id …)` it
      # replaces built the whole column into an ephemeral table twice per connection. Same
      # answer: that subquery filtered `IS NOT NULL` and `cid` is never NULL, so NOT IN's
      # three-valued trap (any NULL in the list makes it NULL, i.e. never delete) could not arise.
      h2_conns.each do |cid|
        conn.exec("DELETE FROM h2_frames WHERE conn_id = ? AND NOT EXISTS (SELECT 1 FROM flows WHERE h2_conn_id = ?)", cid, cid)
      end
    end

    # The empty History screen only needs to distinguish an empty project
    # from a filter without matches. Keep read errors visible to the caller.
    def flows_empty? : Bool
      @db.query_one("SELECT NOT EXISTS(SELECT 1 FROM flows)", as: Int64) != 0
    end

    # The newest flow id, or nil in an empty project. A rightmost-leaf seek on the primary
    # key — measured at ~6 ms including process startup on a 50k-flow / 3.4 GB project, so it
    # is free enough to run per cursored read.
    def max_flow_id : Int64?
      @db.query_one?("SELECT MAX(id) FROM flows", as: Int64?)
    rescue
      nil
    end

    # How many flows are past `through` or named in `ids`, and the bytes they hold: what a filter
    # that reads bodies has to read to answer for them.
    def flow_volume(through : Int64, ids : Array(Int64)) : {Int64, Int64}
      args = [through] of DB::Any
      args.concat(ids)
      @db.query_one("SELECT COUNT(*), COALESCE(SUM(request_size + COALESCE(response_size, 0)), 0) FROM flows " \
                    "WHERE id > ? OR id IN (#{Array.new(ids.size, "?").join(',')})", args: args, as: {Int64, Int64})
    end

    # The highest flow id this project has ever issued, deleted or not: `sqlite_sequence`'s
    # high-water mark for `flows` (V39), or `MAX(id)` where that row is missing — before the
    # first insert, or on a table whose sequence was reset. 0 when no flow was ever captured. The
    # sequence is CAST because it is only ever an integer when gori wrote it, so a crafted TEXT
    # value still bounds by its number instead of failing the read. nil on a failed read. A forward
    # cursor at or below it is still valid after a delete or a clear, because the next capture is
    # issued above it; only one beyond it cannot come from here.
    def flow_id_high_water : Int64?
      id_high_water("flows")
    end

    # The same mark for `events` (AUTOINCREMENT since it was created), which `list_events`
    # judges a forward cursor against.
    def event_id_high_water : Int64?
      id_high_water("events")
    end

    private def id_high_water(table : String) : Int64?
      @db.query_one?("SELECT MAX(COALESCE((SELECT CAST(seq AS INTEGER) FROM sqlite_sequence WHERE name = '#{table}'), 0), " \
                     "COALESCE((SELECT MAX(id) FROM #{table}), 0))", as: Int64)
    rescue
      nil
    end

    # Every table that cross-references a flow by id, in one place. `ids` nil = every flow is
    # going (a clear), so every reference is dangling; otherwise at most ID_CHUNK ids, detached
    # with one statement per table (see `delete_flows`).
    #
    # Not here, because they are DELETED rather than detached: `js_refs` and `js_ref_scans`
    # (V35) are projections of the flow's own body, meaningless without it, so both callers
    # delete them beside this call — and so do the two retention sweeps (`Store#prune`,
    # `prune_old_flows`), which never reach this method.
    #
    # Until V39 `flows.id` was a plain `INTEGER PRIMARY KEY`, i.e. the rowid, which SQLite REUSES:
    # delete the newest flow (or clear the project) and the next capture was handed the same id. These
    # columns were deliberately left dangling on the assumption that they would resolve to
    # "gone" — they do not, they re-point at whatever traffic takes the id next. Measured: a
    # probe finding promoted to an Issue after a clear cited a flow captured afterwards, and
    # `get_repeater_context` reported a session as seeded from an unrelated request. On a tool
    # whose product is evidence, silently wrong evidence is the worst outcome available;
    # NULLing turns it into absent evidence, which every one of these surfaces already renders
    # honestly.
    #
    # `entity_links` is DELETED rather than kept-and-marked-stale (`links.cr` renders a
    # dangling ref as `(stale)`, which reads better) for the same reason: while ids are
    # reusable, a kept pointer re-binds, and re-binding is strictly worse than losing the
    # pointer. Marking stale becomes the right answer once ids are monotonic, which V39 made
    # them — by an in-place schema edit, not the table rebuild this comment once measured at
    # 16.1 s and refused on open. Moving `entity_links` to kept-and-stale is its own change;
    # until then the delete stays, and so does the NULLing, as defence in depth.
    #
    # `issue_retest_run_steps.flow_id` is nullable, so a saved result loses only its live link;
    # the result row, verdict and copied observation stay intact. `issue_evidence.source_id` is
    # NOT NULL because the snapshot keeps its original provenance, so its flow id is negated as
    # the detached marker used by `RetestStep#detached?` (#1160). Positive ids still identify
    # live sources; the negative value is never a valid History id.
    #
    # `ws_messages.flow_id` is NOT NULL, so a repeater-owned WS row (`repeater_id` set, which
    # `delete_flow_set` deliberately spares) keeps its id. Its session is covered instead:
    # `repeaters.flow_id` is cleared, which is where a surface reads the provenance from.
    # `probe_oast_probes` belongs here even though nothing READS its `flow_id` for display: it
    # COPIES it into a new finding. An outstanding out-of-band probe deliberately outlives the
    # scan that planted it (that is the whole point of the table), so a `history clear` leaves the
    # row while (before V39) resetting the rowid counter — and when the payload finally calls home,
    # `Probe::OutOfBand.detection_for` passes `p.flow_id` into the `Detection`, which
    # `upsert_probe_issue` writes as `probe_issues.sample_flow_id`. So the very failure the note
    # above records as MEASURED — "a probe finding promoted to an Issue after a clear cited a flow
    # captured afterwards" — came back one hop upstream: nulling `sample_flow_id` at clear time
    # does not help when the value is re-supplied afterwards from a row that kept it. This table
    # arrived in a later migration than the list, which is how it came to be missing from a
    # comment that says "every table".
    private def detach_flow_refs(conn : DB::Connection, ids : Array(Int64)?) : Nil
      if ids
        marks = Array.new(ids.size, "?").join(", ")
        args = ids.map(&.as(DB::Any))
        FLOW_REF_TABLES.each do |table|
          conn.exec("UPDATE #{table} SET flow_id = NULL WHERE flow_id IN (#{marks})", args: args)
        end
        conn.exec("UPDATE probe_issues SET sample_flow_id = NULL WHERE sample_flow_id IN (#{marks})", args: args)
        conn.exec("UPDATE probe_issues SET proof_flow_id = NULL WHERE proof_flow_id IN (#{marks})", args: args)
        # `source_id > 0` keeps a row from being negated twice (a repeated id in the set).
        conn.exec("UPDATE issue_evidence SET source_id = -source_id " \
                  "WHERE source_kind = 'flow' AND source_id IN (#{marks}) AND source_id > 0", args: args)
      else
        FLOW_REF_TABLES.each do |table|
          conn.exec("UPDATE #{table} SET flow_id = NULL WHERE flow_id <> #{CAPTURED}")
        end
        conn.exec("UPDATE probe_issues SET sample_flow_id = NULL WHERE sample_flow_id IS NOT NULL")
        conn.exec("UPDATE probe_issues SET proof_flow_id = NULL WHERE proof_flow_id IS NOT NULL")
        conn.exec("UPDATE issue_evidence SET source_id = -source_id " \
                  "WHERE source_kind = 'flow' AND source_id > 0")
      end
    end

    # The tables whose `flow_id` column `detach_flow_refs` nulls. `keep_captured_refs` has already
    # marked the sessions that stay a capture.
    private FLOW_REF_TABLES = {"issues", "repeaters", "fuzz_sessions", "miner_sessions", "sequencer_sessions",
                               "issue_retest_run_steps", "events", "intercept_held", "probe_oast_probes",
                               "probe_planted_tokens", "steps_cells"}

    # Distinct host values for History QL Tab-complete (`host:`). Prefix-filtered
    # (case-insensitive), hard-capped so a huge capture history never materialises
    # the full DISTINCT set on every keystroke. Uses idx_flows_sitemap's leading
    # host column; never raises into the TUI run loop.
    def distinct_hosts(*, prefix : String = "", limit : Int32 = 16,
                       control : QueryControl? = nil) : Array(String)
      lim = limit.clamp(1, 64)
      hosts = [] of String
      if prefix.empty?
        controlled_query("SELECT DISTINCT host FROM flows ORDER BY host LIMIT ?", [lim] of DB::Any, control) do |rs|
          rs.each { hosts << rs.read(String) }
        end
      else
        # Prefix match only (trailing %); escape LIKE metacharacters in the typed prefix.
        # No `lower(host)` around the column: LIKE folds ASCII itself (see QL.contains_cond),
        # and wrapping it only added a per-row allocation to a keystroke-rate query.
        pat = "#{QL.like_escape(prefix.downcase)}%"
        controlled_query("SELECT DISTINCT host FROM flows WHERE host LIKE ? ESCAPE '\\' ORDER BY host LIMIT ?",
          [pat, lim] of DB::Any, control) do |rs|
          rs.each { hosts << rs.read(String) }
        end
      end
      hosts
    rescue ex
      raise ex if ex.is_a?(QueryCancelled)
      [] of String
    end

    # Flow counts by status and state, for the Project tab's status-distribution chart. The
    # state is here because a status alone cannot say how a flow ended: a dropped or failed
    # flow has status nil or 0, like one still pending, and History's status cell
    # (`Tui::FlowStatus`) tells them apart by state. A state this build has no member for
    # reads as nil.
    #
    # The unary `+` keeps the planner off `idx_flows_status`: that index orders the GROUP BY
    # but lacks `state`, so it fetched every row, and `state` is stored after the body BLOBs
    # (an overflow-chain walk per row, see V37). Without it the scan is `idx_flows_list`,
    # which covers both columns; `spec/store/list_index_spec.cr` pins the plan. That scan is
    # wider than the status-only one it replaced (12 ms against 1.5 ms at 100k flows,
    # `bench/store_bench.cr`), and the Project tab runs it on entry, not on a poll. Returns []
    # on error.
    STATUS_COUNTS_SQL = "SELECT status, state, COUNT(*) FROM flows GROUP BY +status, +state"

    def flow_status_counts : Array({Int32?, FlowState?, Int64})
      rows = [] of {Int32?, FlowState?, Int64}
      @db.query(STATUS_COUNTS_SQL) do |rs|
        rs.each { rows << {rs.read(Int32?), FlowState.from_value?(rs.read(Int32)), rs.read(Int64)} }
      end
      rows
    rescue
      [] of {Int32?, FlowState?, Int64}
    end

    # SQLite's per-connection change counter (PRAGMA data_version): it bumps when
    # another connection commits. In gori the long-lived writer fiber holds one
    # pool connection, and this read uses a different pool connection — so own
    # commits via exec_task/insert_flow/update_* ALSO bump the value seen here,
    # not only a second gori process. The TUI polls this for live refresh and
    # must treat bumps as "maybe us, maybe a peer": soft-sync and skip unchanged
    # session state (never full-restore on every tick).
    def data_version : Int64
      @db.scalar("PRAGMA data_version").as(Int64)
    rescue
      0_i64 # never crash the run loop over a poll
    end

    # What changed in the captured flows WITHOUT a FlowEvent saying so. A reader that applies
    # every event and finds this unmoved has missed nothing, so a `data_version` move it sees
    # is this process's own, already described commit and the list need not be queried again.
    #
    # `peer` moves for another process's commit: `PRAGMA data_version` read on the WRITER's
    # connection leaves out that connection's own commits, which is exactly what `data_version`
    # above cannot do. It carries the connection's number too, because a replacement starts a
    # new count. `silent` moves for this process's deletes, clears and retention sweeps, and
    # for an event dropped on a full channel.
    #
    # `spec/store/flow_changes_spec.cr` lists every statement that writes these tables, so a
    # new silent one cannot be added unnoticed.
    record FlowChanges, peer : {Int32, Int64}, silent : Int64

    # nil when it cannot be told (no writer connection yet, or one about to be replaced): the
    # caller must then assume everything changed.
    def flow_changes : FlowChanges?
      return nil if @writer_conn_suspect || !(conn = @writer_conn)
      version = conn.scalar("PRAGMA data_version").as(Int64)
      FlowChanges.new({@writer_conn_epoch, version}, @silent_flow_changes)
    rescue
      nil
    end

    # Stands still while nothing but captured traffic was committed, by this process or another,
    # so a reader of issues, links or notes that finds it unmoved has nothing to read again.
    # nil when it cannot be told: the caller must then assume a change. Read it BEFORE the rows
    # it vouches for.
    #
    # Every generic write counts as an edit unless it is tagged `background:`, so a new writer
    # that forgets this only costs a refresh. Another process's commit always counts, captured
    # traffic included, because SQLite says that it happened and not what it was.
    def edit_mark : {Int32, Int64, Int64}?
      return nil if @writer_conn_suspect || !(conn = @writer_conn)
      {@writer_conn_epoch, conn.scalar("PRAGMA data_version").as(Int64), @edit_commits}
    rescue
      nil
    end

    # Earliest flow timestamp (unix MICROSECONDS — the flows.created_at unit) for
    # the "project creation" fallback in the Project tab (min(created_at) of
    # captured traffic; nil for brand new). Callers must divide by 1_000_000 for
    # Time.unix (which expects seconds).
    def earliest_created_at : Int64?
      @db.query_one?("SELECT MIN(created_at) FROM flows", as: Int64?)
    end

    # Latest flow timestamp, the other end of the capture window. `earliest_created_at`
    # alone answers "when did this project start" and is read as if it answered "how old is
    # this data" — the opposite end. Same unit and same nil-when-empty contract.
    def latest_created_at : Int64?
      @db.query_one?("SELECT MAX(created_at) FROM flows", as: Int64?)
    end

    # Sum of all captured wire sizes (request + response) across flows. Used for
    # Project tab overview of total data volume (distinct from on-disk DB size).
    def total_size : Int64
      sql = "SELECT COALESCE(SUM(request_size + COALESCE(response_size, 0)), 0) FROM flows"
      @db.scalar(sql).as(Int64)
    rescue
      0_i64 # same poll-reader degrade as `count`/`data_version` above
    end

    # Distinct (host, method, target) endpoints for building the Sitemap tree,
    # honouring an optional filter (the Scope lens). Bounded by `limit` so a huge
    # history can't materialize an unbounded DISTINCT set into memory (a sitemap
    # with thousands of endpoints is already past human-scannable).
    SITEMAP_MAX = 10_000

    # A distinct sitemap endpoint keyed by TRANSPORT (scheme/port/http_version), not
    # just host/method/target — so the same path over http vs https vs h2 stays
    # separate instead of collapsing into one row. Carries the observed status set +
    # success/error counts + first/last-seen so the transport's health is visible.
    #
    # `sample_id` is ONE flow of the group, picked the way `representative_flow_id` picks the
    # flow a TUI node opens: the newest that has a response, else the newest. It is read in the
    # same aggregate, so it is a flow the filter matched and has this exact transport key, and
    # a caller can open it by id instead of re-querying by host and path (#2022).
    record SitemapEntry,
      scheme : String, host : String, port : Int32, http_version : String,
      method : String, target : String,
      statuses : String?, count : Int64, ok : Int64, errors : Int64,
      first_seen : Int64, last_seen : Int64, sample_id : Int64

    # ORDER BY names every GROUP BY column, so the ordering is TOTAL and the `LIMIT` cut is
    # deterministic. Six columns key a group and only two ordered it, so `GET /x` and
    # `POST /x` — and https:443 vs http:80 vs HTTP/2 on one path — tied completely, and which
    # survived the cut was unspecified. With no cursor on this read, a group that loses an
    # arbitrary tiebreak is not on a later page; it is unreachable.
    #
    # The success bucket starts at 100, not 200: status 101 is exactly what `proto:ws` means
    # (see ql.cr), so every WebSocket endpoint reported "N attempts, 0 successes, 0 errors".
    # A NULL status stays in neither bucket on purpose — a Pending flow has no outcome yet —
    # so ok + errors can legitimately be less than count.
    #
    # `offset` is what makes the cut above a PAGE rather than a ceiling: the ordering is
    # total, so `offset` walks the whole set deterministically instead of leaving everything
    # past `limit` permanently out of reach.
    #
    # The GROUP BY is spelled in the ORDER BY's order, which is `idx_flows_sitemap`'s (V38):
    # the planner then groups straight off the covering index and stops after the page. In
    # the old order (`scheme, host, …`) it scanned the table and sorted every row twice. The
    # group set is the same either way. The order inside `statuses` was never specified and
    # follows whichever index the planner picks for the filter (ascending off this one).
    def sitemap_entries_detailed(filter : QL::Filter = QL::EMPTY, limit : Int32 = SITEMAP_MAX, *,
                                 offset : Int32 = 0, raise_on_error : Bool = false,
                                 control : QueryControl? = nil) : Array(SitemapEntry)
      rows = [] of SitemapEntry
      args = filter.args.dup
      args << limit
      args << offset
      sql = "SELECT scheme, host, port, http_version, method, target, " \
            "GROUP_CONCAT(DISTINCT status), COUNT(*), " \
            "SUM(CASE WHEN status BETWEEN 100 AND 399 THEN 1 ELSE 0 END), " \
            "SUM(CASE WHEN status = 0 OR status >= 400 THEN 1 ELSE 0 END), " \
            "MIN(created_at), MAX(created_at), " \
            "COALESCE(MAX(CASE WHEN status IS NOT NULL THEN id END), MAX(id)) " \
            "FROM flows WHERE #{filter.sql} " \
            "GROUP BY host, target, method, scheme, port, http_version " \
            "ORDER BY host, target, method, scheme, port, http_version LIMIT ? OFFSET ?"
      controlled_query(sql, args, control) do |rs|
        rs.each do
          rows << SitemapEntry.new(
            rs.read(String), rs.read(String), rs.read(Int32), rs.read(String),
            rs.read(String), rs.read(String),
            rs.read(String?), rs.read(Int64), rs.read(Int64), rs.read(Int64),
            rs.read(Int64), rs.read(Int64), rs.read(Int64))
        end
      end
      rows
    rescue ex : QueryCancelled
      raise ex
    rescue ex
      raise ex if raise_on_error
      ::Log.warn { "sitemap query failed: #{ex.message}" } # gori.log, not STDERR (see #search, #411)
      [] of SitemapEntry
    end

    # How many flows one active tool (`FlowSource::Kind#active?`) sent to one origin endpoint.
    # `path` is the target cut at its query: a fuzz sweep over `?q=` sends a new target per
    # payload, and every one of them tested the same endpoint.
    record CoverageEntry, scheme : String, host : String, port : Int32, method : String,
      path : String, source : String, count : Int64

    # The read `endpoint_coverage` runs, held here so `spec/store/sitemap_index_spec.cr` plans
    # exactly it. The active tokens are enum constants, so they are spelled into the SQL.
    COVERAGE_SQL = "SELECT scheme, host, port, method, " \
                   "substr(target, 1, instr(target || '?', '?') - 1) AS path, source, COUNT(*) " \
                   "FROM flows WHERE source IN (#{FlowSource::Kind.active.join(", ") { |k| "'#{k.token}'" }}) " \
                   "GROUP BY scheme, host, port, method, path, source"

    # Every active tool's RECORDED flows, grouped per origin endpoint and tool — the History
    # half of the sitemap's coverage (`Sitemap::Coverage`). Unfiltered on purpose: whether an
    # endpoint was tested does not depend on which of its flows a query shows.
    #
    # `source` sits after the body BLOBs, so reading it off the table would walk every active
    # row's overflow chain. `idx_flows_list` (V37) covers every column read here, so the
    # planner scans that index and never touches a row (`spec/store/sitemap_index_spec.cr`
    # pins the plan). Release build: 6 ms at 20k flows, 41 ms at 100k, against 33 ms / 362 ms
    # for the same read off the table.
    def endpoint_coverage : Array(CoverageEntry)
      rows = [] of CoverageEntry
      @db.query(COVERAGE_SQL) do |rs|
        rs.each do
          rows << CoverageEntry.new(rs.read(String), rs.read(String), rs.read(Int32), rs.read(String),
            rs.read(String), rs.read(String), rs.read(Int64))
        end
      end
      rows
    end

    # One saved Fuzzer run's stored results, grouped by the request line they were rendered
    # with: the run's `scheme://host:port` target, the line cut at its query (or at its LF when
    # it has none), and how many results carried it.
    record FuzzRunCoverage, origin : String, request_line : Bytes, count : Int64

    # The saved-run half of the coverage. A sweep is recorded in History only on request, but a
    # saved run (`save_results`, `--save`, the TUI's save) keeps every result's request
    # (`keep_bodies` is forced to all), and its request line names the endpoint: `wire` when
    # the send seam rewrote the template (`$NAME`), else `request` — what
    # `Fuzz::HistoryRecord` records, so a sweep both saved and recorded keys the same. The
    # run row itself holds only the origin. A WebSocket run's request is a frame, not a request
    # line, and a compacted result holds no request: both are skipped.
    #
    # Read run by run, and a run that has ended is read once: every `list_sitemap` scanned every
    # saved row (150 ms at 300,000 in a release build), and a sweep in the same process took that
    # for the target's own delay.
    def fuzz_run_coverage : Array(FuzzRunCoverage)
      runs = [] of {Int64, Int64, String, Bool}
      @db.query("SELECT id, created_at, target, status IN ('running', 'saving') FROM fuzz_runs " \
                "WHERE websocket = 0") do |rs|
        rs.each { runs << {rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int64) != 0} }
      end
      kept = {} of {Int64, Int64} => Array({Bytes, Int64})
      held = 0
      counts = Hash({String, Bytes}, Int64).new(0_i64)
      runs.each do |(id, created_at, target, live)|
        lines = @fuzz_run_lines[{id, created_at}]? || fuzz_run_lines(id)
        unless live || held + lines.size > RUN_LINES_KEPT
          kept[{id, created_at}] = lines
          held += lines.size
        end
        lines.each { |(line, count)| counts[{target, line}] += count }
      end
      @fuzz_run_lines = kept
      counts.map { |(target, line), count| FuzzRunCoverage.new(target, line, count) }
    end

    # How many request lines are kept over all runs. A sweep of the path has one per payload, and
    # one that does not fit is read again.
    private RUN_LINES_KEPT = 20_000
    # Each ended run's request lines, by its id and its creation: an id can be used again.
    @fuzz_run_lines = {} of {Int64, Int64} => Array({Bytes, Int64})

    # Cut at the query in SQL, so a sweep of `?q=` groups into one row rather than handing back
    # one line per payload to parse. A `?` past the LF is a header's, not the target's. `wire` is
    # non-NULL only on a rewritten result, so only there is its overflow walked. Cooperative
    # (`controlled_query`), as one run can hold every row there is.
    private def fuzz_run_lines(run_id : Int64) : Array({Bytes, Int64})
      lines = [] of {Bytes, Int64}
      controlled_query("SELECT CASE WHEN q > 0 AND q < lf THEN substr(request, 1, q - 1) " \
                       "ELSE substr(request, 1, lf) END AS line, COUNT(*) " \
                       "FROM (SELECT request, instr(request, X'3F') AS q, instr(request, X'0A') AS lf " \
                       "FROM (SELECT COALESCE(wire, request) AS request FROM fuzz_results WHERE run_id = ?) " \
                       "WHERE request IS NOT NULL) WHERE lf > 0 GROUP BY line",
        [run_id] of DB::Any, QueryControl.new) do |rs|
        rs.each { lines << {rs.read(Bytes), rs.read(Int64)} }
      end
      lines
    end

    #
    # `control` makes the read cooperative (`controlled_query`): the Sitemap's `/` bar runs
    # this on a worker fiber, and the DISTINCT scan over the flow table is the two thirds of
    # a reload that scales with retention rather than with the capped tree. A cancelled read
    # raises `QueryCancelled` past the rescue below — cancellation is never an empty tree.
    def sitemap_entries(filter : QL::Filter = QL::EMPTY, limit : Int32 = SITEMAP_MAX, *,
                        offset : Int32 = 0,
                        raise_on_error : Bool = false, control : QueryControl? = nil) : Array({String, String, String})
      rows = [] of {String, String, String}
      args = filter.args.dup
      args << limit
      args << offset
      # `method` is SELECTed, so it must ORDER too, or the LIMIT cut between two rows that
      # differ only by method is arbitrary — and with no cursor here the loser is unreachable.
      # `offset` is that cursor: with a total ordering it pages the whole set.
      controlled_query("SELECT DISTINCT host, method, target FROM flows WHERE #{filter.sql} " \
                       "ORDER BY host, target, method LIMIT ? OFFSET ?", args, control) do |rs|
        rs.each { rows << {rs.read(String), rs.read(String), rs.read(String)} }
      end
      rows
    rescue ex : QueryCancelled
      raise ex
    rescue ex
      # The Sitemap's `/` filter feeds user QL here; a malformed term or a query
      # too complex for SQLite raises. The live TUI must never crash (degrade to no
      # matches, mirrors #search); the one-shot CLI passes raise_on_error so a failed
      # query reads distinctly from a genuinely empty tree.
      raise ex if raise_on_error
      ::Log.warn { "sitemap query failed: #{ex.message}" } # gori.log, not STDERR (see #search, #411)
      [] of {String, String, String}
    end

    # One distinct endpoint of the ORIGIN-keyed Sitemap tree (#1371): the (host, method,
    # target) `sitemap_entries` returns plus the scheme and port it was sent over, so
    # `http://h:19021/x` and `https://h:8443/x` stay two endpoints under two roots.
    record SitemapOriginEntry, scheme : String, host : String, port : Int32,
      method : String, target : String

    # Distinct (scheme, host, port, method, target) endpoints — what the Sitemap tab and
    # `gori run sitemap` build their tree from (`Sitemap.build`). Same contract as
    # `sitemap_entries` just above (the filter, the cap, `offset`, `control`, the degrade),
    # with the origin kept. `sitemap_entries` stays for the readers that ask about a HOST on
    # purpose (MCP `collapse_transport`, the JS-reference "requested" check).
    #
    # The ORDER BY names every selected column in `idx_flows_sitemap`'s order (V38), so the
    # LIMIT cut is deterministic and the planner reads the distinct set straight off the
    # covering index (`spec/store/sitemap_index_spec.cr` pins the plan). The cap counts origin
    # keys, which are at least as many as the host-level rows for the same history.
    def sitemap_origin_entries(filter : QL::Filter = QL::EMPTY, limit : Int32 = SITEMAP_MAX, *,
                               offset : Int32 = 0, raise_on_error : Bool = false,
                               control : QueryControl? = nil) : Array(SitemapOriginEntry)
      rows = [] of SitemapOriginEntry
      args = filter.args.dup
      args << limit
      args << offset
      controlled_query("SELECT DISTINCT host, target, method, scheme, port FROM flows WHERE #{filter.sql} " \
                       "ORDER BY host, target, method, scheme, port LIMIT ? OFFSET ?", args, control) do |rs|
        rs.each do
          host, target, method = rs.read(String), rs.read(String), rs.read(String)
          rows << SitemapOriginEntry.new(rs.read(String), host, rs.read(Int32), method, target)
        end
      end
      rows
    rescue ex : QueryCancelled
      raise ex
    rescue ex
      # Same degrade as `sitemap_entries`: the live TUI never crashes over a bad `/` query, and
      # the one-shot CLI passes raise_on_error so a failed read is not an empty tree.
      raise ex if raise_on_error
      ::Log.warn { "sitemap query failed: #{ex.message}" } # gori.log, not STDERR (see #search, #411)
      [] of SitemapOriginEntry
    end

    # One (endpoint, status, content-type) group — the unit the retest diff
    # (`Gori::Diff`) aggregates a snapshot from.
    #
    # Grouped in SQL rather than GROUP_CONCAT'd into one row per endpoint: a
    # `Content-Type` value may legitimately contain the comma GROUP_CONCAT joins on, so
    # a concatenated set could not be split back apart — and the diff has to be able to
    # say WHICH content types an endpoint answered with. One extra row per distinct
    # (status, content-type) pair is cheap; a real endpoint has one or two.
    #
    # `min_size`/`max_size` are the RESPONSE bytes and are NULL for a group whose flows
    # never got a response (SQLite's MIN/MAX skip NULLs, so a group that mixes pending
    # and complete flows still reports the sizes it does have). `flow_id` is the newest
    # flow in the group — the concrete capture a surface drills into.
    record EndpointObservation,
      host : String, method : String, target : String,
      status : Int32?, content_type : String?,
      count : Int64, min_size : Int64?, max_size : Int64?,
      first_seen : Int64, last_seen : Int64, flow_id : Int64

    # Bound on the grouped rows above. Deliberately larger than SITEMAP_MAX: this query
    # groups by (status, content-type) on top of the endpoint, so the same history yields
    # more rows here than the sitemap does — and a diff that silently dropped a host would
    # report its endpoints as "not seen on this side", which is the one lie this feature
    # exists to avoid. A caller that hits the cap is told (see `Diff::Snapshot#truncated?`).
    ENDPOINT_OBSERVATION_MAX = 40_000

    # Distinct (host, method, target, status, content-type) groups for the retest diff,
    # honouring an optional filter (the Scope lens / a QL narrowing).
    #
    # ORDER BY names every GROUP BY column, so the ordering is TOTAL and the `LIMIT` cut is
    # deterministic — same reason as `sitemap_entries_detailed`, and the same consequence
    # if it were not: with no cursor on this read, a group that loses an arbitrary tiebreak
    # is not on a later page, it is unreachable. It reads `idx_flows_sitemap` (V38) covered;
    # the grouping still sorts, because that index keys the transport ahead of `status`.
    def endpoint_observations(filter : QL::Filter = QL::EMPTY, limit : Int32 = ENDPOINT_OBSERVATION_MAX, *,
                              raise_on_error : Bool = false) : Array(EndpointObservation)
      rows = [] of EndpointObservation
      args = filter.args.dup
      args << limit
      sql = "SELECT host, method, target, status, content_type, COUNT(*), " \
            "MIN(response_size), MAX(response_size), MIN(created_at), MAX(created_at), MAX(id) " \
            "FROM flows WHERE #{filter.sql} " \
            "GROUP BY host, target, method, status, content_type " \
            "ORDER BY host, target, method, status, content_type LIMIT ?"
      @db.query(sql, args: args) do |rs|
        rs.each do
          rows << EndpointObservation.new(
            rs.read(String), rs.read(String), rs.read(String),
            rs.read(Int32?), rs.read(String?), rs.read(Int64),
            rs.read(Int64?), rs.read(Int64?), rs.read(Int64), rs.read(Int64), rs.read(Int64))
        end
      end
      rows
    rescue ex
      # Same stance as #sitemap_entries: a live surface degrades to no matches rather than
      # tearing down, and the one-shot CLI passes raise_on_error so a failed query reads
      # distinctly from a genuinely empty project.
      raise ex if raise_on_error
      ::Log.warn { "endpoint observation query failed: #{ex.message}" }
      [] of EndpointObservation
    end
  end
end
