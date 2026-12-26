require "../page_routes"

module Gori
  class Store
    # --- applications whose screens nothing names (`PageRoutes.unseen?`) ---------

    # What the flows say of one origin: how many pages it answered, at which addresses (the first
    # `PageRoutes::SERVED_PAGES`), and how many times a page on it read data from another origin.
    private record ScreenCount, pages : Int32 = 0, paths : Array(String) = [] of String, calls : Int32 = 0 do
      def page(path : String) : ScreenCount
        new = paths.size < PageRoutes::SERVED_PAGES && !paths.includes?(path)
        ScreenCount.new(pages + 1, new ? paths + [path] : paths, calls)
      end

      def call : ScreenCount
        ScreenCount.new(pages, paths, calls + 1)
      end

      def unseen? : Bool
        PageRoutes.unseen?(pages, paths.size, calls)
      end
    end

    private alias ScreenCounts = Hash({String, String, Int32}, ScreenCount)

    # The counts of the flows up to `flows`. `waiting` had no answer yet, so they are in none and are
    # asked about again.
    private record ScreenTally, flows : {Int64, Int64}, counts : ScreenCounts, waiting : Array(Int64)

    # Flows asked about again, the newest first. An event stream may never have its answer. What a
    # larger burst leaves behind is not counted until a delete makes the count start over.
    private WAITING_MAX = 200

    @screen_tally : ScreenTally? = nil

    # The origins of the applications the Sitemap has no `route` row for and cannot: they read their
    # data from another origin, and a request there names no page.
    #
    # Of the flows `page_routes` last read, so a caller asks for the pages first. Counting the flows
    # over again would double what a poll pays when nothing is new.
    #
    # Only a remark hangs on this, so a read that fails answers none.
    def unseen_screens(control : QueryControl? = nil) : Set({String, String, Int32})
      page_routes(control) unless @page_routes_memo
      pages = @page_routes_memo || return Set({String, String, Int32}).new
      flows = pages.flows
      tally = @screen_tally
      # An answer moves neither the count nor the newest id, so as long as one is missing it is asked for.
      unless tally && tally.flows == flows && tally.waiting.empty?
        held = control || QueryControl.new
        hold_control(held)
        begin
          tally = @screen_tally = read_screen_tally(tally, flows, held)
        ensure
          release_control(held)
        end
      end
      unseen = tally.counts.compact_map { |origin, count| origin if count.unseen? }.to_set
      pages.list.each { |route| unseen.delete(route.origin) } unless unseen.empty?
      unseen
    rescue ex
      raise ex if control && ex.is_a?(QueryCancelled)
      ::Log.warn { "unseen screens not read: #{ex.message}" }
      Set({String, String, Int32}).new
    end

    private def read_screen_tally(tally : ScreenTally?, flows : {Int64, Int64}, control : QueryControl) : ScreenTally
      tally = nil if tally && flows_deleted?(tally.flows, flows)
      # A copy: a cancelled read must leave the memo as it was.
      counts = tally ? tally.counts.dup : ScreenCounts.new
      waiting = [] of Int64
      if tally && !tally.waiting.empty?
        ids = tally.waiting
        tally_answers("id IN (#{ids.map { "?" }.join(',')})", ids.map(&.as(DB::Any)), counts, waiting, control)
      end
      tally_answers("id > ? AND id <= ?", [tally ? tally.flows[0] : 0_i64, flows[0]] of DB::Any, counts, waiting, control)
      ScreenTally.new(flows, counts, waiting.last(WAITING_MAX))
    end

    # Count the client flows `where` names into `counts`. All of it comes off the covering index but
    # the head of a data call, which says what page sent it.
    private def tally_answers(where : String, args : Array(DB::Any), counts : ScreenCounts,
                              waiting : Array(Int64), control : QueryControl) : Nil
      known = {} of String => {String, String, Int32}?
      controlled_query("SELECT id, scheme, host, port, target, state = #{FlowState::Pending.value} AS waiting, " \
                       "CASE WHEN NOT #{HTML_ANSWER} THEN (SELECT h.request_head FROM flows h WHERE h.id = f.id) END " \
                       "FROM flows f INDEXED BY idx_flows_list WHERE #{where} AND #{CLIENT_FLOWS} AND " \
                       "(waiting OR (method = 'GET' AND status BETWEEN 200 AND 299 AND (#{HTML_ANSWER} OR content_type LIKE '%json%'))) " \
                       "ORDER BY id", args + client_sources, control) do |rs|
        rs.each do
          id, scheme, host, port = rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64).to_i32
          target, pending, head = rs.read(String), rs.read(Int64) == 1, rs.read(Bytes?)
          next waiting << id if pending
          answered = {scheme, host.downcase, port}
          if head
            referer = PageRoutes.referer(head) || next
            known.clear if known.size >= PAGE_ROUTES_MAX
            from = known.fetch(referer) { known[referer] = PageRoutes.origin_only(referer) }
            count(counts, from, &.call) if from && from != answered
          else
            count(counts, answered, &.page(Sitemap.path_part(Sitemap.node_path(target))))
          end
        end
      end
    end

    # A `Referer` can name any site there is, so past the cap only origins already met are counted.
    private def count(counts : ScreenCounts, origin : {String, String, Int32}, & : ScreenCount -> ScreenCount) : Nil
      before = counts[origin]?
      return if before.nil? && counts.size >= PAGE_ROUTES_MAX
      counts[origin] = yield before || ScreenCount.new
    end
  end
end
