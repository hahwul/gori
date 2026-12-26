require "db"
require "../page_routes"

module Gori
  class Store
    # --- pages no captured request fetched (`PageRoutes`, V65) -------------------

    # Most routes kept from each source, the newest first. An application has hundreds of screens;
    # past this it is one address per record, and the tree is no longer a map.
    PAGE_ROUTES_MAX = 5_000

    # What `page_routes` last answered, and for which rows. `sent` holds the pages requests were
    # sent from, each with the newest; `shown` the ones hooked pages reported, each with its
    # address and document. Neither holds a page a captured request fetched. `cut` is how many
    # origins the project held when pages of others were left out, or nil when none were.
    private record PageRouteMemo, sent : Hash(PageRoutes::Key, Int64), shown : Hash(PageRoutes::Key, {String, String}),
      flows : {Int64, Int64}, reports : {Int64, Int64, Int64}, list : Array(PageRoutes::Route), capped : Bool, cut : Int32?

    @page_routes_memo : PageRouteMemo? = nil

    # {scheme, host lowercased, port} → the spellings of that host in `flows`.
    private alias HostSpellings = Hash({String, String, Int32}, Array(String))

    # Keep the addresses one hooked page showed, and evict the ones seen longest ago past `cap`.
    # What names no page (`PageRoutes.reported`) is dropped, `document` included.
    def record_page_routes(scheme : String, host : String, port : Int32, addresses : Array(String),
                           document : String, cap : Int32 = PAGE_ROUTES_MAX) : Nil
      pages = addresses.compact_map { |address| PageRoutes.reported(address) }
      return if pages.empty?
      document = PageRoutes.reported(document).try(&.[0]) || "/"
      ts = now_us
      exec_task ->(c : DB::Connection) {
        pages.each do |path, address|
          c.exec("INSERT INTO page_routes (last_at, scheme, host, port, path, address, document) VALUES (?,?,?,?,?,?,?) " \
                 "ON CONFLICT(scheme, host, port, path) DO UPDATE SET last_at = excluded.last_at, " \
                 "address = excluded.address, document = excluded.document",
            ts, scheme, host.downcase, port, path, address, document)
        end
        c.exec("DELETE FROM page_routes WHERE id IN " \
               "(SELECT id FROM page_routes ORDER BY last_at DESC, id DESC LIMIT -1 OFFSET ?)", cap)
        nil
      }
    end

    # The pages a client was on that no captured request fetched, on origins the project holds
    # traffic for, ordered by origin and path. The second value says the cap was hit.
    #
    # The Sitemap asks on every reload while capture runs, so the answer is memoized on a reading
    # of both tables and only the flows added since are read, as `flow_origins` does it. A deleted
    # flow starts over: it can take a route's only evidence, or the request that fetched a page.
    #
    # `control` as in `sitemap_origin_entries`. The read always has one, because the first covers
    # every flow and the capture shares this thread (P6). `filter` keeps the pages a query matches.
    def page_routes(control : QueryControl? = nil, *, filter : PageRoutes::Filter? = nil,
                    raise_on_error : Bool = false) : {Array(PageRoutes::Route), Bool}
      flows = @db.query_one("SELECT COALESCE(MAX(id), 0), COUNT(*) FROM flows", as: {Int64, Int64})
      # A page reported again keeps its row and may have moved to another document, so the times
      # count too, as in `dom_events_fingerprint`.
      reports = @db.query_one("SELECT COALESCE(MAX(id), 0), COUNT(*), COALESCE(SUM(last_at & 4294967295), 0) FROM page_routes",
        as: {Int64, Int64, Int64})
      memo = @page_routes_memo
      unless memo && memo.flows == flows && memo.reports == reports
        held = control || QueryControl.new
        hold_control(held)
        begin
          memo = @page_routes_memo = read_page_routes(memo, flows, reports, held)
        ensure
          release_control(held)
        end
      end
      {filter && !filter.all? ? matching_routes(memo.list, filter, control) : memo.list, memo.capped}
    rescue ex
      # A caller that brought no control asked for no cancelling: only `close` can have.
      raise ex if raise_on_error || (control && ex.is_a?(QueryCancelled))
      ::Log.warn { "page routes not read: #{ex.message}" }
      {[] of PageRoutes::Route, false}
    end

    # Pages judged by one statement: seven values each, and an old SQLite takes 999.
    private ROUTE_BATCH = 100

    # The ones of `routes` that `filter` matches. SQLite judges a row made of each address by the
    # SQL the query compiles to for `flows`, so a page shows exactly where a request for it would.
    # Its `method` is empty, for a bare word reads that column too.
    private def matching_routes(routes : Array(PageRoutes::Route), filter : PageRoutes::Filter,
                                control : QueryControl?) : Array(PageRoutes::Route)
      kept = [] of PageRoutes::Route
      routes.each_slice(ROUTE_BATCH) do |batch|
        args = [] of DB::Any
        batch.each_with_index do |r, i|
          in_scope = filter.scope.try(&.listed_in_scope?(r.scheme, r.host, r.port, r.request_address)) || false
          args << i << r.scheme << r.host << r.port << "" << r.address << in_scope
        end
        rows = "SELECT column1 AS n, column2 AS scheme, column3 AS host, column4 AS port, column5 AS method, " \
               "column6 AS target, column7 AS in_scope FROM (VALUES #{Array.new(batch.size, "(?,?,?,?,?,?,?)").join(',')})"
        controlled_query("SELECT n FROM (#{rows}) WHERE #{filter.ql.sql} ORDER BY n", args + filter.ql.args, control) do |rs|
          rs.each { kept << batch[rs.read(Int32)] }
        end
      end
      kept
    end

    # Which of `origins` the Sitemap draws with nothing in its bar (`PageRoutes.pick`): the ones
    # with an endpoint that `lens` leaves, and that `untested` does not drop as tested. Spelled as
    # captured.
    def origins_drawn(origins : Array({String, String, Int32}), lens : QL::Filter, untested : Sitemap::Coverage?,
                      control : QueryControl? = nil) : Array(Sitemap::Origin)
      return [] of Sitemap::Origin if origins.empty?
      hosts = captured_hosts
      origins.compact_map do |origin|
        scheme, _, port = origin
        spelled = (hosts[origin]? || [] of String).sort.find do |host|
          endpoint_drawn?(QL::Filter.new("host = ? AND scheme = ? AND port = ?", [host, scheme, port] of DB::Any), lens, untested, control)
        end
        Sitemap::Origin.new(scheme, spelled, port) if spelled
      end
    end

    # One endpoint answers, unless some are dropped as tested. Then the first few most often do.
    private def endpoint_drawn?(here : QL::Filter, lens : QL::Filter, untested : Sitemap::Coverage?, control : QueryControl?) : Bool
      here = QL.and(here, lens)
      return !sitemap_origin_entries(here, 1, raise_on_error: true, control: control).empty? unless untested
      {100, SITEMAP_MAX}.any? do |limit|
        entries = sitemap_origin_entries(here, limit, raise_on_error: true, control: control)
        untested.reject_tested!(entries)
        !entries.empty?
      end
    end

    # The ones of `paths` that captured requests have, at the path or below it, in any spelling of
    # the host and in the absolute form a proxy client sends. Seeks on `idx_flows_sitemap`.
    def captured_paths(paths : Array(PageRoutes::Key), control : QueryControl? = nil) : Set(PageRoutes::Key)
      found = Set(PageRoutes::Key).new
      return found if paths.empty?
      hosts = captured_hosts
      starts = {} of {String, String, Int32} => Array({String, String})
      asked = paths.each_with_index.flat_map do |(key, i)|
        origin = {key[0], key[1], key[2]}
        (starts[origin] ||= target_starts(origin, hosts)).map { |(spelled, start)| {i, spelled, key[0], key[2], start + key[3]} }
      end
      asked.each_slice(ROUTE_BATCH) do |batch|
        args = [] of DB::Any
        batch.each { |row| row.each { |value| args << value } }
        flow = "EXISTS (SELECT 1 FROM flows INDEXED BY idx_flows_sitemap WHERE host = column2 AND scheme = column3 AND port = column4 AND"
        # '0' is the byte after '/', and '@' the one after '?'.
        controlled_query("SELECT column1 FROM (VALUES #{Array.new(batch.size, "(?,?,?,?,?)").join(',')}) WHERE " \
                         "#{flow} target = column5) OR #{flow} target >= column5 || '/' AND target < column5 || '0') " \
                         "OR #{flow} target >= column5 || '?' AND target < column5 || '@')", args, control) do |rs|
          rs.each { found << paths[rs.read(Int32)] }
        end
      end
      found
    end

    # {host as captured, what a target on `origin` has before its path}. The absolute form is asked
    # about only where a request used it.
    private def target_starts(origin : {String, String, Int32}, hosts : HostSpellings) : Array({String, String})
      scheme, _, port = origin
      (hosts[origin]? || [] of String).flat_map do |spelled|
        starts = [{spelled, ""}]
        absolute = @db.query_one?("SELECT 1 FROM flows WHERE host = ? AND scheme = ? AND port = ? AND target >= ? AND target < ? LIMIT 1",
          spelled, scheme, port, "#{scheme}://", "#{scheme}:/0", as: Int64)
        absolute ? starts.concat(absolute_forms(scheme, spelled, port).map { |form| {spelled, form} }) : starts
      end
    end

    # Its port spelled or not.
    private def absolute_forms(scheme : String, spelled : String, port : Int32) : Array(String)
      authority = Url.authority(scheme, spelled, port)
      authorities = authority.ends_with?(":#{port}") ? [authority] : [authority, "#{authority}:#{port}"]
      authorities.map { |a| "#{scheme}://#{a}" }
    end

    private def captured_hosts : HostSpellings
      host_spellings(flow_origins(@db.query_one("SELECT COALESCE(MAX(id), 0), COUNT(*) FROM flows", as: {Int64, Int64})))
    end

    # The captured request that loaded `route`'s document, the newest a client sent, or nil when
    # none is known. One answered with HTML before what the page's scripts fetched from the same
    # path (`/app?_rsc=…`), and a GET before anything else sent there.
    def page_route_document(route : PageRoutes::Route) : Int64?
      path = route.document || return nil
      flows = @db.query_one("SELECT COALESCE(MAX(id), 0), COUNT(*) FROM flows", as: {Int64, Int64})
      found = [] of {Int32, Int32, Int64}
      each_page_query({route.scheme, route.host, route.port, path}, host_spellings(flow_origins(flows)), flows[0]) do |rows, args|
        @db.query_one?("SELECT #{HTML_ANSWER} AS html, method = 'GET' AS get, id FROM flows INDEXED BY idx_flows_list " \
                       "WHERE id IN (#{rows}) AND #{CLIENT_FLOWS} ORDER BY html DESC, get DESC, id DESC LIMIT 1",
          args: args + client_sources, as: {Int32, Int32, Int64})
          .try { |hit| found << hit }
      end
      found.max?.try(&.[2])
    end

    # Whether a flow was answered with a page.
    private HTML_ANSWER = "COALESCE(content_type LIKE 'text/html%' OR content_type LIKE 'application/xhtml+xml%', 0)"

    private def read_page_routes(memo : PageRouteMemo?, flows : {Int64, Int64}, reports : {Int64, Int64, Int64},
                                 control : QueryControl) : PageRouteMemo
      hosts = host_spellings(flow_origins(flows))
      memo = nil if memo && page_routes_stale?(memo, flows, hosts)
      after = memo ? memo.flows[0] : 0_i64
      # A page can be fetched after it was navigated to. Asked of the added flows, not of every
      # route: thousands of them would cost tens of milliseconds a tick.
      fetched = memo ? fetched_pages(after, flows[0], control) : Set(PageRoutes::Key).new
      sent = memo ? memo.sent.reject { |key, _| fetched.includes?(key) } : {} of PageRoutes::Key => Int64
      shown = memo ? memo.shown.reject { |key, _| fetched.includes?(key) } : {} of PageRoutes::Key => {String, String}
      uncaptured(referring_pages(after, flows[0], control), sent, hosts, flows[0], control)
      unless memo && memo.reports == reports
        # Read whole: the table is small, and an eviction takes rows from the old end of it.
        shown = uncaptured(reported_pages, shown, hosts, flows[0], control, replace: true)
      end
      sent, capped, cut = newest_sent(sent, hosts, memo)
      PageRouteMemo.new(sent, shown, flows, reports, page_route_list(sent, shown, hosts), capped, cut)
    end

    # Whether the added flows are not enough to bring `memo` up to date. A page that was cut may be
    # on the origin that joined since.
    private def page_routes_stale?(memo : PageRouteMemo, flows : {Int64, Int64}, hosts : HostSpellings) : Bool
      flows_deleted?(memo.flows, flows) || (!memo.cut.nil? && memo.cut != hosts.size)
    end

    # `sent` within its cap, with what `memo` holds as `capped` (a page of the project's own origins
    # was left out) and `cut` (one of another was). Every site that links here is a referrer too.
    # Those are kept, since their origin may be captured later, but they never take a page's place.
    private def newest_sent(sent : Hash(PageRoutes::Key, Int64), hosts : HostSpellings,
                            memo : PageRouteMemo?) : {Hash(PageRoutes::Key, Int64), Bool, Int32?}
      capped, cut = memo ? {memo.capped, memo.cut} : {false, nil}
      return {sent, capped, cut} if sent.size <= PAGE_ROUTES_MAX
      ours, others = sent.partition { |key, _| hosts.has_key?({key[0], key[1], key[2]}) }
      capped ||= ours.size > PAGE_ROUTES_MAX
      cut = hosts.size if others.size > PAGE_ROUTES_MAX
      return {sent, capped, cut} if {ours.size, others.size}.max <= PAGE_ROUTES_MAX
      {[ours, others].flat_map(&.sort_by! { |(_, id)| -id }.first(PAGE_ROUTES_MAX)).to_h, capped, cut}
    end

    private def host_spellings(origins : Set({String, String, Int32})) : HostSpellings
      hosts = HostSpellings.new
      origins.each { |(scheme, host, port)| (hosts[{scheme, host.downcase, port}] ||= [] of String) << host }
      hosts
    end

    # `pages` joined into `known`, without the ones a captured request fetched. A page already in
    # `known` is not asked about again. `replace` answers only what `pages` holds.
    private def uncaptured(pages : Hash(PageRoutes::Key, T), known : Hash(PageRoutes::Key, T), hosts : HostSpellings,
                           upto : Int64, control : QueryControl, *, replace : Bool = false) : Hash(PageRoutes::Key, T) forall T
      out = replace ? {} of PageRoutes::Key => T : known
      pages.each_with_index do |(key, value), i|
        control.progress if i % 64 == 0
        control.check!
        out[key] = value if known.has_key?(key) || !page_captured?(key, hosts, upto)
      end
      out
    end

    private def page_route_list(sent : Hash(PageRoutes::Key, Int64), shown : Hash(PageRoutes::Key, {String, String}),
                                hosts : HostSpellings) : Array(PageRoutes::Route)
      list = (sent.keys | shown.keys).compact_map do |key|
        scheme, host, port, path = key
        next unless hosts.has_key?({scheme, host, port})
        address, document = shown[key]? || {nil, nil}
        PageRoutes::Route.new(scheme, host, port, path, sent[key]?, document, address)
      end
      list.sort_by! { |r| {r.host, r.scheme, r.port, r.path} }
    end

    private def reported_pages : Hash(PageRoutes::Key, {String, String})
      pages = {} of PageRoutes::Key => {String, String}
      @db.query("SELECT scheme, host, port, path, address, document FROM page_routes ORDER BY id") do |rs|
        rs.each do
          key = {rs.read(String), rs.read(String), rs.read(Int64).to_i32, rs.read(String)}
          pages[key] = {rs.read(String), rs.read(String)}
        end
      end
      pages
    end

    # A flow a client sent (`PageRoutes::CLIENT_SOURCES`), or one from before sources were recorded.
    private CLIENT_FLOWS = "(source IS NULL OR source IN (#{PageRoutes::CLIENT_SOURCES.map { "?" }.join(',')}))"

    private def client_sources : Array(DB::Any)
      PageRoutes::CLIENT_SOURCES.map(&.token.as(DB::Any))
    end

    # The pages the client requests in (after, upto] name as their referrer, each with the newest.
    # The sources come off the covering index: `source` is stored behind the bodies, and reading
    # it from the row walks every page they fill. The head sits before them.
    private def referring_pages(after : Int64, upto : Int64, control : QueryControl) : Hash(PageRoutes::Key, Int64)
      pages = {} of PageRoutes::Key => Int64
      args = [after, upto].map(&.as(DB::Any)) + client_sources
      known = {} of String => PageRoutes::Key? # an application names the same few pages over and over
      controlled_query("SELECT id, request_head FROM flows WHERE id IN (SELECT id FROM flows INDEXED BY idx_flows_list " \
                       "WHERE id > ? AND id <= ? AND #{CLIENT_FLOWS}) ORDER BY id", args, control) do |rs|
        rs.each do
          id = rs.read(Int64)
          referer = PageRoutes.referer(rs.read(Bytes)) || next
          known.clear if known.size >= PAGE_ROUTES_MAX
          key = known.fetch(referer) { known[referer] = PageRoutes.resolve(referer) }
          pages[key] = id if key
        end
      end
      pages
    end

    # What the flows in (after, upto] requested, as page keys.
    private def fetched_pages(after : Int64, upto : Int64, control : QueryControl) : Set(PageRoutes::Key)
      out = Set(PageRoutes::Key).new
      controlled_query("SELECT DISTINCT scheme, host, port, target FROM flows INDEXED BY idx_flows_list " \
                       "WHERE id > ? AND id <= ?", [after, upto] of DB::Any, control) do |rs|
        rs.each do
          scheme, host, port = rs.read(String), rs.read(String), rs.read(Int64).to_i32
          out << {scheme, host.downcase, port, Sitemap.path_part(Sitemap.node_path(rs.read(String)))}
        end
      end
      out
    end

    # Whether a captured request, whoever sent it, fetched this page. Seeks on
    # `idx_flows_sitemap`, so it is exact where the tree's own read stops at `SITEMAP_MAX`.
    private def page_captured?(key : PageRoutes::Key, hosts : HostSpellings, upto : Int64) : Bool
      each_page_query(key, hosts, upto) do |rows, args|
        return true unless @db.query_one?("#{rows} LIMIT 1", args: args, as: Int64).nil?
      end
      false
    end

    # The query for the flows up to `upto` that requested this page: any method and any query, with
    # or without the trailing slash the tree drops, and in the absolute form a proxy client sends,
    # its port spelled or not. Bounded by the reading the answer is memoized on, for
    # the reason `captured_origins` gives. One query for each spelling of the host, since a client
    # that varies the case would otherwise pass SQLite's limit on the terms of one.
    private def each_page_query(key : PageRoutes::Key, hosts : HostSpellings, upto : Int64, & : String, Array(DB::Any) ->) : Nil
      scheme, host, port, path = key
      path = "" if path == "/" # its other form below is the root itself
      hosts[{scheme, host, port}]?.try &.each do |spelled|
        forms = [path, "#{path}/"]
        forms.concat(absolute_forms(scheme, spelled, port).flat_map { |form| ["#{form}#{path}", "#{form}#{path}/"] })
        from = "SELECT id FROM flows WHERE host = ? AND scheme = ? AND port = ? AND id <= ? AND"
        origin = [spelled, scheme, port, upto] of DB::Any
        args = origin + forms
        rows = String.build do |io|
          io << from << " target IN (" << forms.map { "?" }.join(',') << ')'
          forms.each do |f|
            io << " UNION ALL " << from << " target >= ? AND target < ?"
            args.concat(origin).concat([f + '?', f + '@']) # '@' is the byte after '?'
          end
        end
        yield rows, args
      end
    end
  end
end
