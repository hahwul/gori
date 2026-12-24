require "db"
require "../dom/entry"
require "../dom/stack"
require "../url"

module Gori
  class Store
    # --- DOM events (V59) ----------------------------------------------------
    #
    # What hooked pages reported. See the V59 migration comment for the row's grain.

    # Rows kept, both kinds together. A page can report any number of call sites, so the bound is
    # on the table and not on what one page sends.
    DOM_EVENTS_CAP = 5_000

    record DomEvent,
      id : Int64,
      kind : Dom::Kind,
      first_at : Int64,
      last_at : Int64,
      host : String,
      page : String,
      page_url : String,
      name : String,
      source : String,
      location : String,
      value : String,
      value_size : Int64,
      stack : String,
      origin : String,
      message : String,
      hits : Int64 do
      # `app.js:4:58`: where in the script, by file name alone. Blank when no script was named.
      def place : String
        frame = Dom::Stack.frames("\t#{location}").first? || return ""
        path = Url.origin_path(frame.url)
        # An inline script has the page's own path, which may end in a slash.
        "#{path.rpartition('/').last.presence || path}:#{frame.line}:#{frame.column}"
      end

      # The page's path, without the origin every row of one host repeats.
      def path : String
        Url.origin_path(page)
      end

      def frames : Array(Dom::Frame)
        Dom::Stack.frames(stack)
      end
    end

    private DOM_EVENT_COLUMNS = "id, kind, first_at, last_at, host, page, page_url, name, source, location, " \
                                "value, value_size, stack, origin, message, hits"

    # Merge one page report into the table, and evict the rows seen longest ago past `cap`. A
    # listener that was only registered again keeps the last message it was sent.
    def record_dom_events(host : String, entries : Array(Dom::Entry), cap : Int32 = DOM_EVENTS_CAP) : Nil
      return if entries.empty?
      ts = now_us
      exec_task ->(c : DB::Connection) {
        entries.each do |e|
          c.exec("INSERT INTO dom_events (kind, first_at, last_at, host, page, page_url, name, source, location, " \
                 "value, value_size, stack, origin, message, hits) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) " \
                 "ON CONFLICT(kind, host, page, name, source, location) DO UPDATE SET " \
                 "last_at = excluded.last_at, page_url = excluded.page_url, value = excluded.value, " \
                 "value_size = excluded.value_size, stack = excluded.stack, " \
                 "origin = CASE WHEN excluded.origin = '' THEN origin ELSE excluded.origin END, " \
                 "message = CASE WHEN excluded.origin = '' THEN message ELSE excluded.message END, " \
                 "hits = hits + excluded.hits",
            e.kind.label, ts, ts, host, e.page, e.page_url, e.name, e.source, e.location,
            e.value, e.value_size, e.stack, e.origin, e.message, e.hits)
        end
        c.exec("DELETE FROM dom_events WHERE id IN " \
               "(SELECT id FROM dom_events ORDER BY last_at DESC, id DESC LIMIT -1 OFFSET ?)", cap)
        nil
      }
    end

    # Events of one kind, last seen first. `sourced` leaves out the sink writes whose value
    # matched nothing the page received.
    def dom_events(kind : Dom::Kind, *, sourced : Bool = false, host : String? = nil,
                   limit : Int32 = DOM_EVENTS_CAP, offset : Int32 = 0) : Array(DomEvent)
      where, args = dom_events_where(kind, sourced, host)
      rows = [] of DomEvent
      # `+kind` keeps SQLite off the UNIQUE index, which gives no order: it read and sorted every
      # row of the kind, value and stack included, to return the newest few (10 ms at the cap, 1.4
      # from `last_at`'s index).
      @db.query("SELECT #{DOM_EVENT_COLUMNS} FROM dom_events WHERE +#{where} ORDER BY last_at DESC, id DESC LIMIT ? OFFSET ?",
        args: args + [limit.as(DB::Any), offset.as(DB::Any)]) do |rs|
        rs.each { rows << read_dom_event(rs) }
      end
      rows
    end

    def dom_event_count(kind : Dom::Kind, *, sourced : Bool = false, host : String? = nil) : Int64
      where, args = dom_events_where(kind, sourced, host)
      @db.scalar("SELECT COUNT(*) FROM dom_events WHERE #{where}", args: args).as(Int64)
    end

    # Moves whenever the table does, whichever process wrote it: a new row takes a new id, a row
    # seen again a new `last_at`, and a delete lowers the count. A SUM over the low 32 bits, as in
    # `probe_issues_fingerprint`. Read from `last_at`'s index alone.
    def dom_events_fingerprint : {Int64, Int64, Int64}
      @db.query_one("SELECT COUNT(*), COALESCE(MAX(id), 0), COALESCE(SUM(last_at & 4294967295), 0) FROM dom_events",
        as: {Int64, Int64, Int64})
    end

    def dom_event(id : Int64) : DomEvent?
      @db.query("SELECT #{DOM_EVENT_COLUMNS} FROM dom_events WHERE id = ?", id) do |rs|
        rs.each { return read_dom_event(rs) }
      end
      nil
    end

    # The captured flows an event leads to: the page it ran in, and the script that wrote it.
    # Looked up when asked, since History is pruned and a page may be loaded again.
    def dom_event_flows(event : DomEvent) : {Int64?, Int64?}
      page = flow_id_for_url(event.page_url.partition('#')[0], event.host, "GET")
      script = event.frames.first?.try do |frame|
        url = frame.url.partition('#')[0]
        host = url_host(url)
        host ? flow_id_for_url(url, host, "GET") : nil
      end
      {page, script}
    end

    private def url_host(url : String) : String?
      span = Url.authority_span(url) || return nil
      String.new(url.to_slice[span.host_start...span.host_end])
    end

    def delete_dom_event(id : Int64) : Bool
      exec_row("DELETE FROM dom_events WHERE id = ?", id)
    end

    def clear_dom_events : Bool
      exec_ok("DELETE FROM dom_events")
    end

    private def dom_events_where(kind : Dom::Kind, sourced : Bool, host : String?) : {String, Array(DB::Any)}
      where = "kind = ?"
      args = [kind.label.as(DB::Any)]
      where += " AND source <> ''" if sourced
      if host
        where += " AND host = ? COLLATE NOCASE"
        args << host
      end
      {where, args}
    end

    private def read_dom_event(rs : DB::ResultSet) : DomEvent
      DomEvent.new(rs.read(Int64), Dom::Kind.parse?(rs.read(String)) || Dom::Kind::Sink,
        rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
        rs.read(String), rs.read(String), rs.read(String), rs.read(Int64), rs.read(String), rs.read(String),
        rs.read(String), rs.read(Int64))
    end
  end
end
