require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# User-defined History columns (#819) as the LIST draws them: the header, the value, the miss,
# and the read budget. The last one is the acceptance criterion with no visible symptom — a
# column that quietly extracted every row in the window instead of every row on screen would
# look identical and cost a frame per scroll.

private class CountingStore < Gori::Store
  getter get_flow_calls = 0
  getter field_reads = [] of {Gori::Store::HistoryField, Array(Int64)}
  getter last_body_max : Int32? = nil

  def reset_counts : Nil
    @field_reads.clear
    @get_flow_calls = 0
    @last_body_max = nil
  end

  def each_history_fields(ids : Array(Int64), fields : Gori::Store::HistoryField, & : Gori::Store::HistoryFields ->) : Nil
    @field_reads << {fields, ids.dup}
    super { |data| yield data }
  end

  def get_flow(id : Int64, *, body_max : Int32? = nil) : Gori::Store::FlowDetail?
    @get_flow_calls += 1
    @last_body_max = body_max
    super
  end
end

private def tmp_store(&)
  path = File.tempname("gori-hcol", ".db")
  store = CountingStore.open(path).as(CountingStore)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# Each flow gets its own `created_at`, as real capture does (unix micros at the moment of the
# request) — the column memo is keyed on it, and a fixture that stamped every row with the same
# instant would be testing a store that does not exist.
private CLOCK = [1_700_000_000_000_000_i64]

private def add_flow(store, id_header : String?, *, complete = true, body : String? = nil)
  CLOCK[0] += 1000
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: "http", host: "h.test", port: 80,
    method: "GET", target: "/x", http_version: "HTTP/1.1",
    head: "GET /x HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  if complete
    head = String.build do |io|
      io << "HTTP/1.1 200 OK\r\n"
      io << "X-Request-Id: " << id_header << "\r\n" if id_header
      io << "\r\n"
    end
    store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: 200, head: head.to_slice, body: body.try(&.to_slice)))
  end
  id
end

private def header_column(label = "RID", selector = "x-request-id",
                          kind = Gori::ExtractKind::Header, width = 0) : Gori::Store::DisplayColumn
  Gori::Store::DisplayColumn.new(1_i64, 0, label, Gori::MessageSide::Response, kind, selector, 0, 0, width)
end

private def screen_rows(view : HistoryView, w = 120, h = 14) : Array(String)
  backend = MemoryBackend.new(w, h)
  view.render_list(Screen.new(backend), Rect.new(0, 0, w, h))
  (0...h).map { |y| backend.row(y) }
end

private def screen_text(view : HistoryView, w = 120, h = 14) : String
  screen_rows(view, w, h).join("\n")
end

describe "HistoryView — user-defined columns" do
  it "draws the label as a column head and the extracted value on each row" do
    tmp_store do |store|
      add_flow(store, "alpha-1")
      add_flow(store, "beta-2")

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)

      text = screen_text(view)
      text.should contain("RID")
      text.should contain("alpha-1")
      text.should contain("beta-2")
    end
  end

  # BLANK, never the selector, and never `—`: `—` is already SRC's word for "gori does not
  # know", and a column whose descriptor simply did not match this message is not that.
  it "leaves the cell empty for a flow the descriptor does not match" do
    tmp_store do |store|
      add_flow(store, "alpha-1")
      add_flow(store, nil)

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)

      text = screen_text(view)
      text.should contain("alpha-1")
      text.should_not contain("x-request-id")
    end
  end

  # P8, and the acceptance criterion this feature is most likely to quietly break: the window
  # holds up to MAX_ROWS, the screen holds a dozen, and only the dozen may be read.
  it "extracts only the rows on screen, and remembers what it extracted" do
    tmp_store do |store|
      40.times { |i| add_flow(store, "id-#{i}") }

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)
      view.rows.size.should eq(40)

      # A 14-row card leaves ~10 list rows after the filter bar, the header and the divider.
      store.reset_counts
      screen_text(view)
      store.get_flow_calls.should eq(0)
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, view.rows.first(11).map(&.id)}])

      store.reset_counts
      screen_text(view)
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0)

      view.select_row(11)
      screen_text(view)
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, [view.rows[11].id]}])
    end
  end

  # A Pending flow's response has not landed, so its answer is provisional — but the memo is
  # keyed on STATE, so it is cached like any other row and re-extracted exactly once, when the
  # response arrives. Refusing to cache Pending at all instead re-read the TOP of the list on
  # every frame, which during live capture is precisely where the Pending rows are.
  it "re-reads a pending flow once — when it settles — and not once per frame" do
    tmp_store do |store|
      id = add_flow(store, nil, complete: false)

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)
      screen_text(view).should_not contain("later-1")

      # Still Pending, still on screen: the second frame must cost nothing.
      store.reset_counts
      screen_text(view)
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0)

      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nX-Request-Id: later-1\r\n\r\n".to_slice))
      view.reload(store)
      store.reset_counts
      screen_text(view).should contain("later-1")
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, [id]}])
      store.get_flow_calls.should eq(0)
      store.reset_counts
      screen_text(view)
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0)
    end
  end

  # The pane grants a PREFIX of the set. A column too narrow to draw must not cost the 512 KiB
  # BLOB read and the content-decode that come with it — the budget is asked of what is drawn.
  it "does not read the body for a body-scoped column the pane is too narrow to draw" do
    tmp_store do |store|
      add_flow(store, "alpha-1", body: %({"id":"json-9"}))

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([
        header_column(label: "FIRST", width: 10),
        Gori::Store::DisplayColumn.new(2_i64, 1, "JID", Gori::MessageSide::Response,
          Gori::ExtractKind::JsonPath, "id", 0, 0, 10),
      ])
      view.reload(store)

      # Wide: both drawn, so the body is read and the jsonpath resolves.
      screen_text(view, w: 140).should contain("json-9")

      store.last_body_max.should eq(Gori::DisplayColumns::BODY_CAP)
      store.field_reads.should be_empty

      # Only FIRST is granted here, so a response head suffices.
      store.reset_counts
      view.forget_column_values
      narrow = screen_text(view, w: 78)
      narrow.should contain("alpha-1")
      narrow.should_not contain("json-9")
      store.get_flow_calls.should eq(0)
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, [view.rows.first.id]}])
    end
  end

  # Each column is granted `width + 1` and drawn one cell in, so the spare cell is a LEADING gap.
  # Charged at the back instead, the last column's final cell fell off the frame's hairline and
  # the row's right margin moved by one the moment a column was configured.
  it "ends the column block flush with the frame, exactly where DUR ends without one" do
    tmp_store do |store|
      add_flow(store, "abcdefgh")

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column(label: "RID", width: 8)])
      view.reload(store)
      row = screen_rows(view, w: 120).find! { |r| r.includes?("h.test") }

      # An 8-wide column holding an 8-character value fills its cell exactly, so the row's last
      # painted cell IS the block's last cell. Flush with the frame means the rstripped row is
      # the full pane width; charged at the back it was 119 — one dead cell at the hairline, and
      # a right margin that moved the moment a column was configured.
      row.should contain("abcdefgh")
      row.rstrip.size.should eq(120)
    end
  end

  # `flows.id` was a REUSABLE rowid before V39: a clear restarted numbering, and the next
  # capture landed on an id the memo may still be holding. Keying on the id alone painted the
  # CLEARED flow's value on the new one's row — the one failure a display column must never have.
  it "does not serve a cleared flow's value to a new flow that reuses its rowid" do
    tmp_store do |store|
      old_id = add_flow(store, "before-clear")

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)
      screen_text(view).should contain("before-clear")

      # Straight at the STORE, not through `HistoryView#clear` — the view drops the memo on its
      # own clear/delete paths, and this is the case those two cannot cover: a peer process
      # wiping the project. The `{id, created_at}` key is what has to hold here.
      store.clear_flows
      reissue_rowids(store)
      new_id = add_flow(store, "after-clear")
      new_id.should eq(old_id) # the rowid really was reused — otherwise this proves nothing

      view.reload(store)
      text = screen_text(view)
      text.should contain("after-clear")
      text.should_not contain("before-clear")
    end
  end

  # The other half of the same hazard, and the one the view CAN close outright: gori's own
  # delete/clear drop the memo, so the next capture onto a reused rowid is read fresh whatever
  # its timestamp.
  it "forgets what it extracted when the view itself clears the project" do
    tmp_store do |store|
      add_flow(store, "before-clear")

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)
      screen_text(view).should contain("before-clear")

      view.clear(store)
      view.@col_values.empty?.should be_true
    end
  end

  # Every cached value was extracted by the OLD descriptors; keeping them would paint one
  # column's values under another's header for as long as the rows stayed on screen.
  it "forgets what it extracted when the column set changes" do
    tmp_store do |store|
      add_flow(store, "alpha-1", body: %({"id":"json-9"}))

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column])
      view.reload(store)
      screen_text(view).should contain("alpha-1")

      view.set_columns([header_column(label: "JID", selector: "id", kind: Gori::ExtractKind::JsonPath)])
      text = screen_text(view)
      text.should contain("JID")
      text.should contain("json-9")
      text.should_not contain("alpha-1")
    end
  end

  # The grant is a PREFIX and never a gap: the set is read left to right, and a middle column
  # silently missing would make the row lie about which value is which. The columns outrank
  # TYPE/SIZE/DUR, which are the cells nobody asked for.
  it "keeps the leftmost columns and drops the built-in cluster when the pane is narrow" do
    tmp_store do |store|
      add_flow(store, "alpha-1")

      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([
        header_column(label: "FIRST", width: 10),
        Gori::Store::DisplayColumn.new(2_i64, 1, "SECOND", Gori::MessageSide::Response,
          Gori::ExtractKind::Header, "x-request-id", 0, 0, 10),
      ])
      view.reload(store)

      wide = screen_text(view, w: 140)
      wide.should contain("FIRST")
      wide.should contain("SECOND")
      wide.should contain("DUR")

      narrow = screen_text(view, w: 78)
      narrow.should contain("FIRST")
      narrow.should_not contain("DUR")
    end
  end

  # The list holds no store of its own; a controller that never handed one over must cost the
  # columns, not the tab.
  it "renders blank cells rather than raising when no store was handed over" do
    tmp_store do |store|
      add_flow(store, "alpha-1")
      view = HistoryView.new
      view.set_columns([header_column])
      view.reload(store)
      # `reload` is not what feeds the columns — only `set_column_store` is, and it was never
      # called here.
      text = screen_text(view)
      text.should contain("RID")
      text.should_not contain("alpha-1")
    end
  end
end

# A flow with a chosen response head, so the CACHE column can read its cache headers.
private def add_cache_flow(store, cache_lines : Array(String) = [] of String) : Int64
  CLOCK[0] += 1000
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: "http", host: "h.test", port: 80,
    method: "GET", target: "/x", http_version: "HTTP/1.1",
    head: "GET /x HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  head = "HTTP/1.1 200 OK\r\n" + cache_lines.map { |l| "#{l}\r\n" }.join + "\r\n"
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: head.to_slice))
  id
end

# The built-in CACHE column (#1247), read from the response head for on-screen rows only.
describe "HistoryView — CACHE column" do
  it "draws the CACHE header and the normalised signal, blank for a response with no cache headers" do
    tmp_store do |store|
      add_cache_flow(store, ["X-Cache: HIT", "Age: 30"])
      add_cache_flow(store, ["CF-Cache-Status: DYNAMIC"])
      add_cache_flow(store) # no cache headers → none → blank

      view = HistoryView.new
      view.set_column_store(store)
      view.set_query("cache:hit OR cache:dynamic OR cache:none")
      view.reload(store)

      text = screen_text(view)
      text.should contain("CACHE")
      text.should contain("HIT")
      text.should contain("DYN")
    end
  end

  it "leaves the CACHE column hidden, and does not read response heads, by default" do
    tmp_store do |store|
      10.times { add_cache_flow(store, ["X-Cache: HIT"]) }
      view = HistoryView.new
      view.set_column_store(store)
      view.reload(store)

      store.reset_counts
      text = screen_text(view)
      text.should_not contain("CACHE")
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0)
    end
  end

  it "shows CACHE when an active saved view filters on cache status" do
    tmp_store do |store|
      add_cache_flow(store, ["X-Cache: HIT"])
      view = HistoryView.new
      view.set_column_store(store)
      view.set_view(Gori::SavedViews::View.new("cache", "Cache hits", "cache:hit", "project"))
      view.reload(store)

      screen_text(view).should contain("CACHE")
    end
  end

  it "reads the head only for rows on screen, and remembers what it read" do
    tmp_store do |store|
      40.times { add_cache_flow(store, ["X-Cache: HIT"]) }
      view = HistoryView.new
      view.set_column_store(store)
      view.set_query("cache:hit")
      view.reload(store)

      store.reset_counts
      screen_text(view)
      store.get_flow_calls.should eq(0)
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, view.rows.first(11).map(&.id)}])

      store.reset_counts
      screen_text(view)
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0) # memoised — a second frame re-reads nothing
    end
  end

  it "shares a single response-head batch with a user column" do
    tmp_store do |store|
      20.times { add_cache_flow(store, ["X-Cache: HIT"]) }
      view = HistoryView.new
      view.set_column_store(store)
      view.set_columns([header_column]) # a user column that also reads the head
      view.set_query("cache:hit")
      view.reload(store)

      store.reset_counts
      text = screen_text(view)
      store.get_flow_calls.should eq(0)
      store.field_reads.should eq([{Gori::Store::HistoryField::ResponseHead, view.rows.first(11).map(&.id)}])
      text.should contain("CACHE")
      text.should contain("HIT")
    end
  end
end

describe "HistoryView optional field reads" do
  it "batches both sides and timing, including a cached nil timing, and reads nothing on repaint" do
    tmp_store do |store|
      8.times { |i| add_flow(store, "row-#{i}") }
      view = HistoryView.new
      view.set_column_store(store)
      view.toggle_ttfb_column
      view.set_columns([header_column, Gori::Store::DisplayColumn.new(2_i64, 1, "SITE",
        Gori::MessageSide::Request, Gori::ExtractKind::Header, "host", 0, 0, 10)])
      view.reload(store)
      text = screen_text(view, 180)
      text.should contain("h.test")
      text.should contain("row-7")
      text.should contain("TTFB")
      store.field_reads.should eq([{Gori::Store::HistoryField::All, view.rows.map(&.id)}])
      store.get_flow_calls.should eq(0)
      store.reset_counts
      screen_text(view, 180).should eq(text)
      store.field_reads.should be_empty
      store.get_flow_calls.should eq(0)
    end
  end

  it "uses the selected preview for timing and headers without reading it twice" do
    previous = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      tmp_store do |store|
        add_cache_flow(store, ["X-Cache: HIT", "X-Request-Id: first"])
        add_cache_flow(store, ["X-Cache: HIT", "X-Request-Id: second"])
        view = HistoryView.new
        view.set_column_store(store)
        view.set_query("cache:hit")
        view.set_columns([header_column])
        view.toggle_ttfb_column
        view.reload(store)
        view.refresh_preview(store)
        store.reset_counts
        lines = screen_rows(view, 180, 26)
        lines[3].should contain("second")
        lines[3].should contain("HIT")
        lines[4].should contain("first")
        store.get_flow_calls.should eq(0)
        fields = Gori::Store::HistoryField::Ttfb | Gori::Store::HistoryField::ResponseHead
        store.field_reads.should eq([{fields, [view.rows[1].id]}])
      end
    ensure
      Gori::Settings.history_preview = previous
    end
  end

  it "reuses the body read for optional cells and leaves deleted rows blank" do
    tmp_store do |store|
      id = add_flow(store, "first", body: %({"id":"value-1"}))
      view = HistoryView.new
      view.set_column_store(store)
      view.set_query("cache:none")
      view.set_columns([header_column(label: "JID", selector: "id", kind: Gori::ExtractKind::JsonPath)])
      view.toggle_ttfb_column
      view.reload(store)
      screen_text(view, 180).should contain("value-1")
      store.get_flow_calls.should eq(1)
      store.field_reads.should be_empty
      store.delete_flow(id).should be_true
      view.set_columns([header_column])
      store.reset_counts
      screen_text(view, 180).should_not contain("first")
      store.get_flow_calls.should eq(0)
      store.field_reads.size.should eq(1)
    end
  end
end
