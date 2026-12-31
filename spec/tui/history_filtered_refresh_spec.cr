require "../spec_helper"

include Gori::Tui

# A History that counts how often its whole question was re-asked.
private class CountingHistory < HistoryView
  getter fetches = 0

  def fetch_search(store : Gori::Store, request : HistoryView::SearchRequest,
                   control : Gori::Store::QueryControl? = nil) : HistoryView::SearchResult
    @fetches += 1
    super
  end
end

# A store whose next `failures` row reads raise, as a pool that cannot open a connection does.
private class RowFailingStore < Gori::Store
  property failures = 0

  def flow_row(id : Int64) : FlowRow?
    return super if @failures == 0
    @failures -= 1
    raise "unable to open database file"
  end
end

private def fr_flow(store : Gori::Store, path : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "fr.test", port: 80, method: "GET",
    target: path, http_version: "HTTP/1.1",
    head: "GET #{path} HTTP/1.1\r\nHost: fr.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
end

private def fr_respond(store : Gori::Store, id : Int64, status : Int32) : Nil
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: status,
    head: "HTTP/1.1 #{status} X\r\n\r\n".to_slice, duration_us: 1_000_i64))
end

private def fr_timed(store : Gori::Store, id : Int64, ms : Int32) : Nil
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 X\r\n\r\n".to_slice, body: Bytes.new(ms), ttfb_us: ms * 500_i64, duration_us: ms * 1_000_i64))
end

private def fr_view(store : Gori::Store, query : String) : CountingHistory
  view = CountingHistory.new
  view.set_query(query)
  view.reload(store)
  view
end

# What the whole question answers right now: the rows a full reload shows.
private def fr_full(store : Gori::Store, query : String) : Array(Int64)
  fr_view(store, query).rows.map(&.id)
end

# The capture tick: deliver the events, then the debounced flush the Runner runs.
private def fr_flush(view : HistoryView, store : Gori::Store, events : Array({Int64, Symbol})) : Nil
  events.each { |(id, kind)| view.on_event(Gori::Store::FlowEvent.new(id, kind), store) }
  sleep HistoryView::FILTER_FLUSH_INTERVAL
  view.flush_filter(store).should be_true
end

# A filtered History under capture is brought up to date from the flow events instead of
# re-running its whole question per flush (a no-match `path:` walked the whole table up to
# 4×/s). Every example checks the list against what a full reload shows.
describe "HistoryView filtered refresh" do
  it "adds a new matching flow without re-asking, keeping the selection" do
    with_store do |store|
      a = fr_flow(store, "/hit/1")
      fr_flow(store, "/miss/1")
      b = fr_flow(store, "/hit/2")
      view = fr_view(store, "path:/hit")
      view.rows.map(&.id).should eq([b, a])
      view.select_row(1) # off the live tail: the highlight stays on its flow
      c = fr_flow(store, "/hit/3")
      fr_flush(view, store, [{c, :inserted}])
      view.fetches.should eq(1)
      view.rows.map(&.id).should eq(fr_full(store, "path:/hit"))
      view.rows.first.id.should eq(c)
      view.selected_id.should eq(a)
    end
  end

  it "ignores a new flow the filter does not match" do
    with_store do |store|
      a = fr_flow(store, "/hit/1")
      view = fr_view(store, "path:/hit")
      m = fr_flow(store, "/miss/2")
      fr_flush(view, store, [{m, :inserted}])
      view.fetches.should eq(1)
      view.rows.map(&.id).should eq([a])
    end
  end

  it "adds a flow whose response makes it match, and drops one whose response stops it" do
    with_store do |store|
      a = fr_flow(store, "/x/1")
      b = fr_flow(store, "/x/2")
      fr_respond(store, a, 500)
      view = fr_view(store, "status:500")
      view.rows.map(&.id).should eq([a])
      fr_respond(store, b, 500)
      fr_flush(view, store, [{b, :updated}])
      view.rows.map(&.id).should eq([b, a])
      fr_respond(store, a, 200) # a peer-style rewrite of the answer, as an update event
      fr_flush(view, store, [{a, :updated}])
      view.rows.map(&.id).should eq([b])
      view.fetches.should eq(1)
      view.rows.map(&.id).should eq(fr_full(store, "status:500"))
    end
  end

  it "re-asks the whole question for a change no flow event describes (a delete)" do
    with_store do |store|
      a = fr_flow(store, "/hit/1")
      b = fr_flow(store, "/hit/2")
      view = fr_view(store, "path:/hit")
      store.delete_flow(a).should be_true
      view.stale_filter # what a data_version move does
      fr_flush(view, store, [] of {Int64, Symbol})
      view.fetches.should eq(2)
      view.rows.map(&.id).should eq([b])
    end
  end

  it "stops remembering moved flows past the cap and re-asks the whole question instead" do
    with_store do |store|
      a = fr_flow(store, "/hit/1")
      view = fr_view(store, "path:/hit")
      # An off-tab History never flushes, so the set must not grow with the capture.
      (1..HistoryView::INC_MAX_UPDATES + 50).each do |i|
        view.on_event(Gori::Store::FlowEvent.new(a + i, :updated), store)
      end
      view.@inc_updated.size.should be <= HistoryView::INC_MAX_UPDATES
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_true
      view.fetches.should eq(2)
      view.rows.map(&.id).should eq([a])
    end
  end

  it "keeps the window at one page, and backfills it from the whole question when it shrinks" do
    with_store do |store|
      (1..HistoryView::PAGE + 2).each { |i| fr_respond(store, fr_flow(store, "/hit/#{i}"), 500) }
      view = fr_view(store, "status:500")
      view.rows.size.should eq(HistoryView::PAGE)
      new_ids = (1..3).map { |i| fr_flow(store, "/hit/new#{i}").tap { |id| fr_respond(store, id, 500) } }
      fr_flush(view, store, new_ids.flat_map { |id| [{id, :inserted}, {id, :updated}] })
      view.fetches.should eq(1)
      view.rows.size.should eq(HistoryView::PAGE)
      view.rows.first.id.should eq(new_ids.last)
      view.rows.map(&.id).should eq(fr_full(store, "status:500"))

      inside = view.rows[10].id
      fr_respond(store, inside, 500) # answered again, still matching: nothing to backfill
      fr_flush(view, store, [{inside, :updated}])
      view.fetches.should eq(1)
      # A row of a FULL window stops matching: the answer below the window has to move up.
      fr_respond(store, inside, 200)
      fr_flush(view, store, [{inside, :updated}])
      view.fetches.should eq(2)
      view.rows.size.should eq(HistoryView::PAGE)
      view.rows.map(&.id).should eq(fr_full(store, "status:500"))
    end
  end

  # A ranking re-sorted the whole table up to 4x/s while capturing.
  it "keeps a ranked list in order from the events, for every rank" do
    with_store do |store|
      r = Random.new(2356)
      ids = (1..12).map { |i| fr_flow(store, "/r/#{i}") }
      ids.first(8).each { |id| fr_timed(store, id, r.rand(50)) }
      Gori::Store::Rank.values.each do |rank|
        view = CountingHistory.new
        view.set_rank(rank)
        view.reload(store)
        expected = -> { store.ranked(nil, rank, HistoryView::PAGE).map(&.id) }
        view.rows.map(&.id).should eq(expected.call)
        kept = view.rows[3].id
        view.select_row(3)
        fresh = fr_flow(store, "/r/new")
        fr_timed(store, fresh, r.rand(50)) # a new flow, answered
        fr_timed(store, ids[8], 99)        # one that was waiting
        fr_timed(store, ids[2], r.rand(50))
        fr_flush(view, store, [{fresh, :inserted}, {fresh, :updated}, {ids[8], :updated}, {ids[2], :updated}])
        view.rows.map(&.id).should eq(expected.call), rank.to_s
        view.selected_id.should eq(kept)
        view.fetches.should eq(1)
      end
    end
  end

  it "re-ranks the whole table once a full window's last place gets worse" do
    with_store do |store|
      first = fr_flow(store, "/r")
      fr_timed(store, first, 1)
      # The rest in one statement: a commit per flow made this the slowest example of the file.
      cols = store.@db.query_all("SELECT name FROM pragma_table_info('flows') WHERE name <> 'id'", as: String)
      store.@db.exec("WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < ?) " \
                     "INSERT INTO flows (#{cols.join(", ")}) " \
                     "SELECT #{cols.join(", ") { |c| c == "duration_us" ? "n.i * 1000" : c }} FROM flows, n WHERE id = ? ORDER BY n.i",
        HistoryView::PAGE + 5, first)
      view = CountingHistory.new
      view.set_rank(Gori::Store::Rank::Slowest)
      view.reload(store)
      expected = -> { store.ranked(nil, Gori::Store::Rank::Slowest, HistoryView::PAGE).map(&.id) }
      view.rows.size.should eq(HistoryView::PAGE)

      slow, quick = fr_flow(store, "/slow"), fr_flow(store, "/quick")
      fr_timed(store, slow, 9_999)
      fr_timed(store, quick, 1)
      fr_flush(view, store, [{slow, :inserted}, {slow, :updated}, {quick, :inserted}, {quick, :updated}])
      view.fetches.should eq(1)
      view.rows.first.id.should eq(slow)
      view.rows.map(&.id).should eq(expected.call)

      last = view.rows[1].id
      fr_timed(store, last, 2) # below everything the window held: a flow under it moves up
      fr_flush(view, store, [{last, :updated}])
      view.fetches.should eq(2)
      view.rows.map(&.id).should eq(expected.call)
    end
  end

  # The Runner's poll sees this process's own commits too. Each one used to re-ask the whole
  # question, the 3 s heartbeat of an idle capture included.
  it "asks again on a poll only for what no flow event described" do
    path = File.tempname("gori-history-poll", ".db")
    store = Gori::Store.open(path)
    begin
      a = fr_flow(store, "/hit/1")
      store.flush
      view = fr_view(store, "path:/hit")
      view.unannounced_change?(store).should be_true # nothing to compare with yet
      view.unannounced_change?(store).should be_false

      store.set_setting("heartbeat", "1")
      b = fr_flow(store, "/hit/2")
      fr_respond(store, b, 200)
      store.flush
      view.unannounced_change?(store).should be_false

      store.delete_flow(a).should be_true
      view.unannounced_change?(store).should be_true

      peer = Gori::Store.open(path)
      fr_flow(peer, "/hit/3")
      peer.close
      view.unannounced_change?(store).should be_true
      view.unannounced_change?(store).should be_false
    ensure
      store.close
      delete_db_files(path)
    end
  end

  it "adds a body: match without re-asking, and leaves a flush with many bodies to the worker" do
    with_store do |store|
      respond = ->(id : Int64, size : Int32) do
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 X\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: ("needle " + "x" * size).to_slice, content_type: "text/plain"))
      end
      fr_flow(store, "/first")
      view = fr_view(store, "body:needle")
      add = ->(size : Int32) { id = fr_flow(store, "/n"); respond.call(id, size); [{id, :inserted}, {id, :updated}] }
      fr_flush(view, store, add.call(10))
      view.fetches.should eq(1)
      view.rows.map(&.id).should eq(fr_full(store, "body:needle"))
      # One body too large to read between two frames, and then too many small ones.
      fr_flush(view, store, add.call(HistoryView::INC_MAX_BODY_BYTES))
      view.fetches.should eq(2)
      fr_flush(view, store, Array.new(HistoryView::INC_MAX_BODIES + 1) { add.call(10) }.flatten)
      view.fetches.should eq(3)
      view.rows.map(&.id).should eq(fr_full(store, "body:needle"))
      # A filter that reads none goes on extending.
      other = fr_view(store, "path:/n")
      fr_flush(other, store, Array.new(HistoryView::INC_MAX_BODIES + 1) { add.call(10) }.flatten)
      other.fetches.should eq(1)
      other.rows.map(&.id).should eq(fr_full(store, "path:/n"))
    end
  end

  it "keeps asking after a search that failed" do
    with_store do |store|
      store.flush
      view = fr_view(store, "path:/hit")
      view.unannounced_change?(store)
      view.apply_search(HistoryView::SearchResult.new([] of Gori::Store::FlowRow, nil, false, nil, "failed"))
      view.unannounced_change?(store).should be_true
      view.unannounced_change?(store).should be_true
      view.reload(store)
      view.unannounced_change?(store).should be_false
    end
  end

  it "stops calling the project empty once its first flow is one the filter hides" do
    with_store do |store|
      view = fr_view(store, "path:/hit")
      view.@no_flows.should be_true
      fr_flush(view, store, [{fr_flow(store, "/miss"), :inserted}])
      view.fetches.should eq(1)
      view.@no_flows.should be_false
    end
  end

  # The event is gone once it is read, and the poll no longer re-reads the page for nothing.
  it "reloads the unfiltered list when the row an event names cannot be read" do
    path = File.tempname("gori-history-row", ".db")
    store = Gori::Store.open(path)
    failing = RowFailingStore.new(DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000"), nil)
    begin
      a = fr_flow(store, "/a")
      view = HistoryView.new
      view.reload(failing)

      b = fr_flow(store, "/b")
      failing.failures = 1
      view.on_event(Gori::Store::FlowEvent.new(b, :inserted), failing)
      view.rows.map(&.id).should eq([a])
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(failing).should be_true
      view.rows.map(&.id).should eq([b, a])

      fr_respond(store, b, 200)
      failing.failures = 1
      view.on_event(Gori::Store::FlowEvent.new(b, :updated), failing)
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(failing).should be_true
      view.rows.first.status.should eq(200)
    ensure
      failing.close
      store.close
      delete_db_files(path)
    end
  end
end

describe "HistoryView chronological insert batches" do
  it "prepends disjoint ids in both display orders and preserves the held selection" do
    previous = Gori::Settings.history_list_order
    begin
      %w[newest oldest].each do |order|
        Gori::Settings.history_list_order = order
        with_store do |store|
          selected = fr_flow(store, "/hit/first")
          fr_flow(store, "/hit/next")
          view = fr_view(store, "path:/hit")
          view.select_row(view.row_index(selected).not_nil!)
          ids = Array.new(4) { |i| fr_flow(store, "/hit/new#{i}") }
          fr_flush(view, store, ids.map { |id| {id, :inserted} })
          view.fetches.should eq(1)
          view.rows.map(&.id).should eq(fr_full(store, "path:/hit"))
          view.selected_id.should eq(selected)
        end
      end
    ensure
      Gori::Settings.history_list_order = previous
    end
  end
end
