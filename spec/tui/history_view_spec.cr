require "../spec_helper"
require "../support/memory_backend"
require "compress/gzip"

include Gori::Tui

private def history_gzip(text : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(text))
  io.to_slice
end

private def add_flow(store, method, target, status = nil, content_type = nil, host = "h.test")
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: host, port: 80,
    method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  if status
    store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: status, head: "HTTP/1.1 #{status} X\r\n\r\nbody".to_slice,
      body: "body".to_slice, content_type: content_type))
  end
  id
end

private def add_sourced_flow(store, target, source, surface = nil, ref = nil, status = 200)
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
    source: source, source_surface: surface, source_ref: ref))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} X\r\n\r\n".to_slice))
  id
end

# Counts the two flow read paths, so a spec can prove WHICH one a code path uses. get_flow
# pulls the full request+response bodies (2 MiB each) while flow_row is a cheap row — and the
# multi-select copy paths run on the single-threaded render loop over up to a page of marks
# (#442), so "rows only" is a property worth pinning rather than re-deriving by reading.
private class CountingStore < Gori::Store
  getter get_flow_calls = 0
  getter flow_row_calls = 0

  def reset_counts : Nil
    @get_flow_calls = 0
    @flow_row_calls = 0
  end

  def flow_row(id : Int64) : Gori::Store::FlowRow?
    @flow_row_calls += 1
    super
  end

  def get_flow(id : Int64, *, body_max : Int32? = nil) : Gori::Store::FlowDetail?
    @get_flow_calls += 1
    super
  end
end

private def tmp_counting_store(&)
  path = File.tempname("gori-hvc", ".db")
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

describe Gori::Tui::HistoryView do
  it "uses live keys in the scope and saved-view chips" do
    previous = Gori::Settings.keymap_overrides
    begin
      Gori::Settings.keymap_overrides = {"scope.toggle-lens" => ["shift-s"], "history.view" => ["shift-v"]}
      with_store do |store|
        view = HistoryView.new
        view.set_registry(Gori::Verbs.registry)
        view.reload(store)
        backend = MemoryBackend.new(100, 12)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 12))
        backend.contains?("⇧S scope:off").should be_true
        backend.contains?("⇧V:all").should be_true
        backend.contains?("v:all").should be_false
      end
    ensure
      Gori::Settings.keymap_overrides = previous
    end
  end

  # These specs assert on RAW body rendering; keep the display-only pretty-printer off
  # so a (future) valid-JSON/XML fixture can't silently reflow and shift assertions.
  before_each { Gori::Settings.pretty_bodies_default = false }

  it "does not advertise slash after another History action takes it" do
    old = Gori::Settings.keymap_overrides
    with_store do |store|
      add_flow(store, "GET", "/x", 200)
      view = HistoryView.new
      view.set_registry(Gori::Verbs.registry)
      view.reload(store)
      Gori::Settings.keymap_overrides = {"history.query" => ["z"]}
      b = MemoryBackend.new(120, 12)
      view.render_list(Screen.new(b), Rect.new(0, 0, 120, 12))
      b.row(0).should contain("z filter")
      Gori::Settings.keymap_overrides = {"history.view" => ["/"]}
      b = MemoryBackend.new(120, 12)
      view.render_list(Screen.new(b), Rect.new(0, 0, 120, 12))
      b.row(0).should contain("filter")
      b.row(0).should_not contain("/ filter")
      b.row(0).should_not contain("z filter")
    end
  ensure
    Gori::Settings.keymap_overrides = old if old
  end

  # The grammar is named where it is read — the moment `/` opens — not on every idle frame
  # after it has been learned, where it also crowded the right-hand chips off a narrow bar.
  it "names only the key on the idle filter bar, and the grammar once `/` opens" do
    with_store do |store|
      add_flow(store, "GET", "/x", 200)
      view = HistoryView.new
      view.reload(store)
      idle = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(idle), Rect.new(0, 0, 140, 12))
      idle.row(0).should contain("/ filter")
      idle.row(0).should_not contain("host:")
      idle.row(0).should_not contain("-term excludes")

      view.start_query
      open = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(open), Rect.new(0, 0, 140, 12))
      open.contains?("host:").should be_true
      open.contains?("-term excludes").should be_true
    end
  end

  # Indexing is off the capture commit, so a live `body:` filter meets flows the index has not
  # reached. They are read, so nothing is missing from the list and there is nothing to say.
  it "lists a body: match the search index has not reached" do
    with_store do |store|
      store.pause_background_index
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "POST", target: "/submit", http_version: "HTTP/1.1",
        head: "POST /submit HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
        body: "lagindexbodytoken".to_slice, source: Gori::FlowSource::Kind::Proxy))

      view = HistoryView.new
      view.start_query
      "body:lagindexbodytoken".each_char { |c| view.query_insert(c) }
      view.reload(store)
      view.@rows.map(&.id).should eq([id])
      view.@query_note.should be_nil
    end
  end

  # #1371: two services on one host must not read identical in the HOST column.
  it "shows a non-default port in the HOST cell, and elides the default one" do
    with_store do |store|
      [{"http", 19011}, {"http", 19999}, {"https", 443}].each do |(scheme, port)|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: scheme, host: "127.0.0.1", port: port,
          method: "GET", target: "/p#{port}", http_version: "HTTP/1.1",
          head: "GET /p#{port} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
      end
      view = HistoryView.new
      view.reload(store)
      backend = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 140, 12))
      row_of = ->(path : String) { (0...12).map { |y| backend.row(y) }.find!(&.includes?(path)) }
      row_of.call("/p19011").should contain("127.0.0.1:19011")
      row_of.call("/p19999").should contain("127.0.0.1:19999")
      row_of.call("/p443").should_not contain("127.0.0.1:443")
    end
  end

  # The port is what tells two services apart, so a HOST cell too narrow for the authority
  # shortens the host and keeps the port.
  it "keeps the port when the HOST cell has to shorten a long host" do
    with_store do |store|
      host = "a-very-long-internal-service-hostname.corp.example.test"
      [19011, 19999].each do |port|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: host, port: port,
          method: "GET", target: "/p#{port}", http_version: "HTTP/1.1",
          head: "GET /p#{port} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
      end
      view = HistoryView.new
      view.reload(store)
      backend = MemoryBackend.new(120, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 12))
      rows = (0...12).map { |y| backend.row(y) }
      rows.find!(&.includes?("/p19011")).should contain("…:19011")
      rows.find!(&.includes?("/p19999")).should contain("…:19999")
    end
  end

  # A `field:` QL does not implement free-texts the WHOLE token, so `hostt:api` runs a literal
  # substring search, matches nothing, and is indistinguishable on this list from "this project
  # has no such traffic". `gori run history` refuses it outright and MCP errors on it; a live bar
  # must not (an operator types `meth` on the way to `method:`), so it is named once the list the
  # query produced is empty.
  it "names a misspelled filter field instead of reporting an empty list" do
    with_store do |store|
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.acme.test", port: 443,
        method: "GET", target: "/v1/me", http_version: "HTTP/1.1",
        head: "GET /v1/me HTTP/1.1\r\nHost: api.acme.test\r\n\r\n".to_slice,
        body: nil, source: Gori::FlowSource::Kind::Proxy))

      view = HistoryView.new
      view.start_query
      "hostt:api".each_char { |c| view.query_insert(c) }
      view.reload(store)

      view.@rows.should be_empty
      view.@query_note.not_nil!.should eq("unknown field `hostt:` — did you mean `host:`?")

      # A pasted URL names no field (`QL.fields_used` says so), so it earns no such note — it
      # is a free-text search that legitimately found nothing.
      pasted = HistoryView.new
      pasted.start_query
      "http://api.acme.test/nope".each_char { |c| pasted.query_insert(c) }
      pasted.reload(store)
      pasted.@query_note.should be_nil
    end
  end

  # `scope:` in the filter bar (#754). The view already holds the Scope it applies for `s`, so a
  # scope TERM is that same predicate asked as a question — including with the lens OFF, which is
  # the state that makes the term worth having at all.
  it "filters by scope: with the `s` lens off, and says when there is no scope to ask about" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200, host: "acme.test")
      add_flow(store, "GET", "/b", 200, host: "evil.test")
      scope = Gori::Scope.load(store)
      view = HistoryView.new
      view.set_scope(scope)
      view.start_query
      "scope:out".each_char { |c| view.query_insert(c) }

      # No scope rules yet: the query is VALID and matches nothing, which on a list is
      # indistinguishable from "no traffic" — so the note names the state instead. (The
      # index-lag note takes precedence over both of these; see the `body:` case below.)
      view.reload(store)
      view.@rows.should be_empty
      view.@query_note.not_nil!.should contain("no scope rules")

      scope.add("include", "host", "acme.test")
      scope.active?.should be_false # `s` still OFF — the term does not need the lens
      view.reload(store)
      view.@rows.map(&.host).should eq(["evil.test"])
      view.@query_note.should be_nil

      # With the lens ON the two compose (in-scope AND out-of-scope = nothing), which is correct
      # and baffling — so that gets a note of its own rather than an unexplained empty list.
      scope.enable
      view.reload(store)
      view.@rows.should be_empty
      view.@query_note.not_nil!.should contain("s lens")
    end
  end

  it "completes the two values scope: takes, which the field name cannot suggest" do
    view = HistoryView.new
    view.start_query
    "scope:".each_char { |c| view.query_insert(c) }
    view.query_suggestions.should eq(["scope:in", "scope:out"])
    view.query_insert('o')
    view.query_suggestions.should eq(["scope:out"])
  end

  # `stub:` was the last field in QL::FIELDS that completed as a NAME and then offered no
  # values — which reads as "this one takes free text" rather than as a closed pair.
  it "completes the two values stub: takes" do
    view = HistoryView.new
    view.start_query
    "stub:".each_char { |c| view.query_insert(c) }
    view.query_suggestions.should eq(["stub:true", "stub:false"])
  end

  describe "the hide-static lens" do
    it "counts as filtering, so live capture cannot push a hidden row onto the list" do
      view = HistoryView.new
      view.filtering?.should be_false
      view.set_hide_static(true)
      view.filtering?.should be_true
    end

    it "changes the search identity, so a toggle reloads" do
      view = HistoryView.new
      before = view.search_identity
      view.set_hide_static(true)
      view.search_identity.should_not eq(before)
    end

    it "ANDs QL.hide_static over the bar, and only while on" do
      with_store do |store|
        view = HistoryView.new
        view.prepare_search(store).not_nil!.filter.sql.should_not contain("static_asset")
        view.set_hide_static(true)
        view.prepare_search(store).not_nil!.filter.sql.should contain(Gori::QL.hide_static.sql)
      end
    end
  end

  it "completes the two values static: takes" do
    view = HistoryView.new
    view.start_query
    "static:".each_char { |c| view.query_insert(c) }
    view.query_suggestions.should eq(["static:true", "static:false"])
  end

  # `proto:` splits the transport off the application protocol, so `proto:wss` means the TLS
  # socket specifically — a distinction the guide teaches and that this pool could not be used
  # to find. The plain form stays first: it is the broader answer.
  it "completes the TLS-qualified proto: spellings beside the plain ones" do
    view = HistoryView.new
    view.start_query
    "proto:w".each_char { |c| view.query_insert(c) }
    view.query_suggestions.should eq(["proto:ws", "proto:wss"])
    view.query_backspace
    view.query_insert('g')
    view.query_suggestions.should eq(["proto:grpc", "proto:grpcs"])
  end

  it "splits the list rect for Req/Res preview when history_preview is on" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      view = HistoryView.new
      list, prev_r = view.list_split(Rect.new(0, 0, 80, 24))
      prev_r.should_not be_nil
      list.h.should be < 24
      list.h.should be >= 6
      (list.h + prev_r.not_nil!.h).should eq(24)

      Gori::Settings.history_preview = false
      list2, prev2 = view.list_split(Rect.new(0, 0, 80, 24))
      prev2.should be_nil
      list2.h.should eq(24)
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  # SIZE and DUR are memoized on their VALUE, like TIME and TYPE beside them — the reason the
  # key is the value and never the row is that a captured flow is drawn PENDING first and
  # settles later. A row-keyed memo would keep painting "—" for a response that has landed.
  it "shows first-byte time beside total duration for a matching History query" do
    with_store do |store|
      id = add_flow(store, "GET", "/timing")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        ttfb_us: 42_000_i64, duration_us: 90_000_i64))
      view = HistoryView.new
      view.set_query("ttfb:>40ms")
      view.set_column_store(store) # the row on screen reads it; the list read does not
      view.reload(store)
      view.rows.first.ttfb_us.should be_nil
      backend = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 140, 12))
      rows = (0...12).map { |y| backend.row(y) }.join("\n")
      rows.should contain("TTFB")
      rows.should contain(Fmt.dur(42_000_i64))
    end
  end

  it "sorts timing columns and returns to capture order" do
    with_store do |store|
      short = add_flow(store, "GET", "/short")
      long = add_flow(store, "GET", "/long")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: short, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        ttfb_us: 80_000_i64, duration_us: 90_000_i64))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: long, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        ttfb_us: 10_000_i64, duration_us: 200_000_i64))
      view = HistoryView.new
      view.set_rank(Gori::Store::Rank::Ttfb)
      view.reload(store)
      view.rows.map(&.id).should eq([short, long])
      view.select_row(1)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: long, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        ttfb_us: 120_000_i64, duration_us: 200_000_i64))
      view.reload(store)
      view.rows.map(&.id).should eq([long, short])
      view.selected_id.should eq(long)
      view.set_rank(Gori::Store::Rank::Slowest)
      view.reload(store)
      view.rows.map(&.id).should eq([long, short])
      view.set_rank(nil)
      view.reload(store)
      view.rows.map(&.id).should eq([long, short])

      view.toggle_ttfb_column
      backend = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 140, 12))
      backend.contains?("TTFB").should be_true
      view.toggle_duration_column
      backend = MemoryBackend.new(140, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 140, 12))
      backend.contains?("DUR").should be_false
    end
  end

  it "re-reads SIZE and DUR once a pending row's response lands" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = false
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/settling", http_version: "HTTP/1.1",
          head: "GET /settling HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        view = HistoryView.new
        view.reload(store)

        draw = -> do
          backend = MemoryBackend.new(120, 12)
          view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 12))
          (0...12).map { |y| backend.row(y) }.join("\n")
        end

        # Pending: DUR reads whatever `Fmt` spells a missing value as — asked rather than
        # written out, so this cannot pin a second spelling of that convention next to the one
        # `Fmt` owns — and SIZE reads the request bytes, the total `size:` counts so far.
        pending = draw.call
        pending.should contain(Fmt.dur(nil))
        pending.should contain(Fmt.size(store.recent_flows(1).first.size))
        pending.should_not contain("3.6KB")

        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: "x".to_slice, content_type: "text/plain",
          body_size: 3_600_i64, duration_us: 42_000_i64))
        view.reload(store)

        settled = draw.call
        settled.should contain("3.6KB") # 41B request + 19B head + 3,600B body
        settled.should contain("42ms")
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  # SIZE is the number `size:` filters on and the CLI and MCP print as `size`: request +
  # response bytes. It used to draw the response alone, so `size:<300` hid a row reading 240B.
  it "draws SIZE as the request + response total that size: filters on" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = false
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/total", http_version: "HTTP/1.1",
          head: "POST /total HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          body: Bytes.new(2_000), body_size: 2_000_i64, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: Bytes.new(100), body_size: 100_i64, duration_us: 1_000_i64))
        view = HistoryView.new
        view.reload(store)
        row = store.recent_flows(1).first
        backend = MemoryBackend.new(120, 12)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 12))
        list = (0...12).map { |y| backend.row(y) }.join("\n")
        list.should contain(Fmt.size(row.size))
        list.should_not contain(Fmt.size(row.response_size))
        store.count_matching(Gori::QL.parse("size:=#{row.size}")).should eq(1)
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "loads a preview detail for the selected flow" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        add_flow(store, "GET", "/preview-me", 200, "text/plain")
        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        view.preview_enabled?.should be_true
        # Render list with preview — must not raise and should paint REQUEST
        backend = MemoryBackend.new(100, 30)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 30))
        rows = (0...30).map { |y| backend.row(y) }.join("\n")
        rows.should contain("REQUEST")
        rows.should contain("RESPONSE")
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "syntax-highlights both sides of the Req/Res preview and follows theme changes" do
    prev = Gori::Settings.history_preview
    saved_theme = Theme.active_name
    begin
      Gori::Settings.history_preview = true
      Theme.apply("goridark")
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/preview", http_version: "HTTP/1.1",
          head: "POST /preview HTTP/1.1\r\nHost: h.test\r\nContent-Type: application/json\r\n\r\n".to_slice,
          body: %({"request_key": 1}).to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 201,
          head: "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\n\r\n".to_slice,
          body: %({"response_key": true}).to_slice, content_type: "application/json"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)

        render_preview = -> do
          backend = MemoryBackend.new(100, 30)
          view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 30))
          backend
        end
        backend = render_preview.call
        start_y = (0...30).find { |y| backend.row(y).includes?("POST /preview HTTP") }.not_nil!
        req_x = backend.row(start_y).index("POST /preview HTTP").not_nil!
        res_x = backend.row(start_y).index("HTTP/1.1 201 Created").not_nil!
        backend.fg_at(req_x, start_y).should eq(Theme.method_color("POST"))
        backend.fg_at(res_x + 9, start_y).should eq(Theme.green)

        req_body_y = (0...30).find { |y| backend.row(y).includes?("request_key") }.not_nil!
        req_key_x = backend.row(req_body_y).index(%("request_key")).not_nil!
        res_body_y = (0...30).find { |y| backend.row(y).includes?("response_key") }.not_nil!
        res_key_x = backend.row(res_body_y).index(%("response_key")).not_nil!
        backend.fg_at(req_key_x, req_body_y).should eq(Theme.syn_header)
        backend.fg_at(res_key_x, res_body_y).should eq(Theme.syn_header)

        old_method = Theme.method_color("POST")
        Theme.apply("goriday")
        Theme.method_color("POST").should_not eq(old_method)
        recolored = render_preview.call # no refresh_preview: the render cache must invalidate
        recolored.fg_at(req_x, start_y).should eq(Theme.method_color("POST"))
      end
    ensure
      Theme.apply(saved_theme)
      Gori::Settings.history_preview = prev
    end
  end

  it "decodes a gzip response in the Req/Res preview" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        plain = %({"decoded_response":true})
        wire = history_gzip(plain)
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/compressed", http_version: "HTTP/1.1",
          head: "GET /compressed HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: wire, content_type: "application/json", content_encoding: "gzip"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        backend = MemoryBackend.new(100, 30)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 30))

        body_y = (0...30).find { |y| backend.row(y).includes?("decoded_response") }.not_nil!
        body_x = backend.row(body_y).index(%("decoded_response")).not_nil!
        backend.fg_at(body_x, body_y).should eq(Theme.syn_header)
        store.get_flow(id).not_nil!.response_body.should eq(wire) # display decode never rewrites evidence
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "caps the decoded response projection in the Req/Res preview" do
    prev_enabled = Gori::Settings.history_preview
    prev_cap = Gori::Settings.preview_body_kib
    begin
      Gori::Settings.history_preview = true
      Gori::Settings.preview_body_kib = 1
      with_store do |store|
        plain = "BEGIN-#{"A" * 3000}-END"
        wire = history_gzip(plain)
        wire.size.should be < Gori::Settings.preview_body_cap # compressed input fits; entity does not
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/compressed-big", http_version: "HTTP/1.1",
          head: "GET /compressed-big HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: wire, content_type: "text/plain", content_encoding: "gzip"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        lines = view.@preview_res_lines.not_nil!
        lines.join("\n").should contain("BEGIN-")
        lines.join("\n").should_not contain("-END")
        lines.last.should eq("… [truncated]")
      end
    ensure
      Gori::Settings.history_preview = prev_enabled
      Gori::Settings.preview_body_kib = prev_cap
    end
  end

  it "shows a binary body as a placeholder in the Req/Res preview, never as text" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        # A PNG signature, a NUL, then bytes that happen to be VALID UTF-8 for a wide
        # grapheme. `scrub` cannot remove those — it only rewrites INVALID sequences — so
        # without the placeholder they reach the terminal and desync its cursor tracking.
        binary = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xE3, 0x81, 0x82]
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/logo.png", http_version: "HTTP/1.1",
          head: "GET /logo.png HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n".to_slice,
          body: binary, content_type: "image/png"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        text = view.@preview_res_lines.not_nil!.join("\n")
        text.should_not contain("あ") # the wide grapheme never reaches the pane
        text.should contain("binary body")
        text.should contain("not shown as text")
        store.get_flow(id).not_nil!.response_body.should eq(binary) # evidence untouched
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "sizes the binary placeholder from the true wire body, not the capped preview slice" do
    # The preview fetches at cap+1, so sizing the placeholder from the bytes in hand would
    # announce every large binary body as exactly the cap.
    prev_enabled = Gori::Settings.history_preview
    prev_cap = Gori::Settings.preview_body_kib
    begin
      Gori::Settings.history_preview = true
      Gori::Settings.preview_body_kib = 1
      with_store do |store|
        cap = Gori::Settings.preview_body_cap
        binary = Bytes.new(cap * 8) { |i| i.zero? ? 0_u8 : (i % 251).to_u8 }
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/big.bin", http_version: "HTTP/1.1",
          head: "GET /big.bin HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n".to_slice,
          body: binary, content_type: "application/octet-stream"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        detail = view.@preview_detail.not_nil!
        detail.response_body.not_nil!.size.should eq(cap + 1) # the slice in hand IS the cap
        line = view.@preview_res_lines.not_nil!.find(&.includes?("binary body")).not_nil!
        line.should contain(Fmt.size(detail.response_wire_body_size))
        line.should_not contain(Fmt.size((cap + 1).to_i64))
      end
    ensure
      Gori::Settings.history_preview = prev_enabled
      Gori::Settings.preview_body_kib = prev_cap
    end
  end

  it "decodes a gzip request in the Req/Res preview, like the detail pane beside it" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        plain = %({"query":"{ me { id } }"})
        wire = history_gzip(plain)
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/graphql", http_version: "HTTP/1.1",
          head: "POST /graphql HTTP/1.1\r\nHost: h.test\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: wire, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        view.@preview_req_lines.not_nil!.join("\n").should contain(plain)
        store.get_flow(id).not_nil!.request_body.should eq(wire) # evidence is still the wire form
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "marks truncation when the Store bounded the ENCODED input but the entity fits under the cap" do
    # The inverse of the "small gzip inflating past cap" case: here the decoded projection is
    # far SMALLER than the cap, so the shown-size test alone reports nothing — yet the pane is
    # showing a prefix, because the body handed to the decoder was already cut at cap+1. Without
    # the second half of the marker test a cut capture reads as a complete one.
    prev_enabled = Gori::Settings.history_preview
    prev_cap = Gori::Settings.preview_body_kib
    begin
      Gori::Settings.history_preview = true
      Gori::Settings.preview_body_kib = 1
      with_store do |store|
        cap = Gori::Settings.preview_body_cap
        # 1-byte chunks: 6 wire bytes ("1\r\nX\r\n") per byte of entity, so the wire form runs
        # past the cap while the de-chunked entity lands nowhere near it.
        io = IO::Memory.new
        (cap * 2).times { io << "1\r\nX\r\n" }
        io << "0\r\n\r\n"
        wire = io.to_slice
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/chunked", http_version: "HTTP/1.1",
          head: "GET /chunked HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice,
          body: wire, content_type: "text/plain"))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        fetched = view.@preview_detail.not_nil!.response_body.not_nil!
        fetched.size.should be > cap # the Store cut the encoded input
        lines = view.@preview_res_lines.not_nil!
        # With the framing still in place every chunk-size line splits out as a bare "1".
        lines.should_not contain("1")
        entity = lines.find { |l| l.starts_with?("XXXX") }.not_nil!
        entity.bytesize.should be < cap       # the entity is nowhere near the cap …
        lines.last.should eq("… [truncated]") # … and the pane still says it is a prefix
      end
    ensure
      Gori::Settings.history_preview = prev_enabled
      Gori::Settings.preview_body_kib = prev_cap
    end
  end

  it "keeps the cached preview projection when a re-fetched flow's bytes have not moved" do
    # A pending / 101 / h2 flow is deliberately let past the immutability guard, so it re-fetches
    # every render tick. The FETCH has to repeat; the decode + scrub/split + highlight rebuild
    # behind it does not, and on a compressed body that is a full inflate per frame. A PENDING
    # flow is used precisely because it cannot take the early return — a Complete h1 flow would
    # pass this test on the old guard and prove nothing. Identity, not equality: a rebuilt array
    # compares equal while having cost exactly what this is here to avoid.
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        plain = %({"query":"{ me { id } }"})
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/graphql", http_version: "HTTP/1.1",
          head: "POST /graphql HTTP/1.1\r\nHost: h.test\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: history_gzip(plain), source: Gori::FlowSource::Kind::Proxy))

        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        view.@preview_detail.not_nil!.row.state.complete?.should be_false # the guard cannot fire
        first_req = view.@preview_req_lines.not_nil!
        first_res = view.@preview_res_lines.not_nil!
        first_req.join("\n").should contain(plain)

        view.refresh_preview(store)
        view.@preview_req_lines.not_nil!.same?(first_req).should be_true
        view.@preview_res_lines.not_nil!.same?(first_res).should be_true

        # …and bytes that DO move still rebuild.
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: history_gzip(%({"landed":true})), content_type: "application/json",
          content_encoding: "gzip"))
        view.refresh_preview(store)
        view.@preview_res_lines.not_nil!.same?(first_res).should be_false
        view.@preview_res_lines.not_nil!.join("\n").should contain("landed")
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "re-fetches the preview of a still-pending flow after its response lands" do
    # The refresh_preview cache guard skips the per-frame get_flow ONLY for a Complete,
    # non-streaming flow (whose bytes are immutable). A pending flow must keep refreshing
    # so the preview picks up the response once it arrives — a guard keyed on the wrong
    # state would freeze the pane on "(empty)".
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        id = add_flow(store, "GET", "/pending") # no response yet → Pending
        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store) # caches the pending detail (no RESPONSE body)

        backend = MemoryBackend.new(100, 30)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 30))
        before = (0...30).map { |y| backend.row(y) }.join("\n")
        before.should contain("(empty)") # RESPONSE side empty while pending
        before.should_not contain("200")

        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\nhi".to_slice,
          body: "hi".to_slice, content_type: "text/plain"))
        view.refresh_preview(store) # NOT skipped: cached detail was pending → re-fetch

        backend2 = MemoryBackend.new(100, 30)
        view.render_list(Screen.new(backend2), Rect.new(0, 0, 100, 30))
        after = (0...30).map { |y| backend2.row(y) }.join("\n")
        after.should contain("200") # RESPONSE now shows the landed response
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  # A NEW filter whose result dropped the selected flow starts at the newest row; the old row
  # INDEX (row 6 of 6) means nothing in a different answer. A flow still in it keeps the cursor.
  it "lands a changed query on the newest row unless the selected flow survives it" do
    with_store do |store|
      a = (0...6).map { |i| add_flow(store, "GET", "/a/#{i}", 200) }
      b = (0...2).map { |i| add_flow(store, "GET", "/b/#{i}", 200) }
      view = HistoryView.new
      view.set_query("path:/a")
      view.reload(store)
      view.move(4)
      view.selected_id.should eq(a[1])
      view.set_query("path:/a/")
      view.reload(store)
      view.selected_id.should eq(a[1]) # still in the answer: stay on it (row 5 of 6)
      view.set_query("path:/b")
      view.reload(store)
      view.selected_id.should eq(b[1]) # gone: the newest row, not the old index clamped
      view.selected.should eq(0)
    end
  end

  it "loads flows newest-first with the newest selected (follow)" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      last = add_flow(store, "POST", "/b", 500)
      view = HistoryView.new
      view.reload(store)
      view.rows.map(&.target).should eq(["/b", "/a"]) # newest first (Burp/Caido style)
      view.selected_id.should eq(last)                # newest selected, at the top
    end
  end

  it "loads flows oldest-first when history_list_order is oldest" do
    prev = Gori::Settings.history_list_order
    begin
      Gori::Settings.history_list_order = "oldest"
      with_store do |store|
        add_flow(store, "GET", "/a", 200)
        last = add_flow(store, "POST", "/b", 500)
        view = HistoryView.new
        view.reload(store)
        view.rows.map(&.target).should eq(["/a", "/b"]) # oldest at top
        view.selected_id.should eq(last)                # follow still tracks newest (bottom)
      end
    ensure
      Gori::Settings.history_list_order = prev
    end
  end

  it "prepends on :inserted (newest on top) and fills status on :updated" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      id = add_flow(store, "GET", "/live") # pending
      view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
      view.rows.first.target.should eq("/live")
      view.rows.first.status.should be_nil

      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 204, head: "HTTP/1.1 204 No Content\r\n\r\n".to_slice))
      view.on_event(Gori::Store::FlowEvent.new(id, :updated), store)
      view.rows.first.status.should eq(204)
    end
  end

  # A card over the list (space menu, palette, a picker, a confirm) holds a following cursor on
  # its flow: the verb it runs reads the cursor when it RUNS, and a capture landing under the
  # card used to become the target. Follow stays on and catches up once the card is gone.
  it "keeps a following cursor on its flow while a card holds it, then resumes" do
    with_store do |store|
      add_flow(store, "GET", "/old", 200)
      looked_at = add_flow(store, "GET", "/looked-at", 200)
      view = HistoryView.new
      held = true
      view.cursor_hold = -> { held }
      view.reload(store)
      view.selected_id.should eq(looked_at)

      arrived = add_flow(store, "GET", "/arrived-under-menu", 200)
      view.on_event(Gori::Store::FlowEvent.new(arrived, :inserted), store)
      view.rows.first.id.should eq(arrived) # the row still lands
      view.selected_id.should eq(looked_at)
      view.follow?.should be_true
      # …and is drawn: the viewport stays at the tail, so it shows above the held row.
      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("/arrived-under").should be_true

      held = false
      newest = add_flow(store, "GET", "/after-close", 200)
      view.on_event(Gori::Store::FlowEvent.new(newest, :inserted), store)
      view.selected_id.should eq(newest)
    end
  end

  # More captures under one open card than the window's slack: the trim must not drop the held
  # row and clamp the cursor onto a neighbour the card's verb would then act on.
  it "never trims away a held cursor's row" do
    [nil, "oldest"].each do |order|
      prev = Gori::Settings.history_list_order
      begin
        Gori::Settings.history_list_order = order if order
        with_store do |store|
          looked_at = add_flow(store, "GET", "/looked-at", 200)
          view = HistoryView.new(max_rows: 10, trim_slack: 4)
          held = true
          view.cursor_hold = -> { held }
          view.reload(store)
          view.selected_id.should eq(looked_at)
          20.times do |i|
            id = add_flow(store, "GET", "/burst/#{i}", 200)
            view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
          end
          view.selected_id.should eq(looked_at)

          held = false
          newest = add_flow(store, "GET", "/after", 200)
          view.on_event(Gori::Store::FlowEvent.new(newest, :inserted), store)
          view.selected_id.should eq(newest)
          view.rows.size.should be <= 10 + 4 # the first un-held insert trims it again
        end
      ensure
        Gori::Settings.history_list_order = prev
      end
    end
  end

  # Reading the preview pane holds a following cursor like a card does, but it can last a
  # whole unattended capture: the window must not keep one row per flow for as long as it
  # does. Past the ceiling the held row is trimmed and the cursor resumes following.
  it "bounds the window while the preview pane holds the cursor" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        looked_at = add_flow(store, "GET", "/looked-at", 200)
        view = HistoryView.new(max_rows: 10, trim_slack: 4)
        view.reload(store)
        view.set_preview_focus(:req)
        view.follow?.should be_true
        5.times do |i|
          id = add_flow(store, "GET", "/early/#{i}", 200)
          view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
        end
        view.selected_id.should eq(looked_at) # the preview keeps its flow (#2028)
        peak = 0
        200.times do |i|
          id = add_flow(store, "GET", "/crawl/#{i}", 200)
          view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
          peak = {peak, view.rows.size}.max
        end
        peak.should be <= 10 * HistoryView::PREVIEW_HOLD_GROWTH
        view.selected_id.should_not be_nil
        view.follow?.should be_true
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  # Off-tab nobody is reading the preview, so a following list follows the tail as it does
  # with the list focused; the hold comes back once History is shown again.
  it "does not hold for preview focus while History is not the active tab" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        looked_at = add_flow(store, "GET", "/looked-at", 200)
        view = HistoryView.new
        shown = false
        view.tab_active = -> { shown }
        view.reload(store)
        view.set_preview_focus(:req)
        arrived = add_flow(store, "GET", "/arrived-off-tab", 200)
        view.on_event(Gori::Store::FlowEvent.new(arrived, :inserted), store)
        view.selected_id.should eq(arrived)
        view.selected_id.should_not eq(looked_at)

        shown = true
        later = add_flow(store, "GET", "/arrived-on-tab", 200)
        view.on_event(Gori::Store::FlowEvent.new(later, :inserted), store)
        view.selected_id.should eq(arrived) # held again: the preview keeps its flow
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "never releases a card's hold, however long the capture" do
    with_store do |store|
      looked_at = add_flow(store, "GET", "/looked-at", 200)
      view = HistoryView.new(max_rows: 10, trim_slack: 4)
      view.cursor_hold = -> { true }
      view.reload(store)
      60.times do |i|
        id = add_flow(store, "GET", "/burst/#{i}", 200)
        view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
      end
      view.selected_id.should eq(looked_at)
    end
  end

  it "holds an oldest-first following cursor the same way" do
    prev = Gori::Settings.history_list_order
    begin
      Gori::Settings.history_list_order = "oldest"
      with_store do |store|
        looked_at = add_flow(store, "GET", "/looked-at", 200)
        view = HistoryView.new
        held = true
        view.cursor_hold = -> { held }
        view.reload(store)
        arrived = add_flow(store, "GET", "/arrived", 200)
        view.on_event(Gori::Store::FlowEvent.new(arrived, :inserted), store)
        view.rows.last.id.should eq(arrived)
        view.selected_id.should eq(looked_at)
        held = false
        newest = add_flow(store, "GET", "/after", 200)
        view.on_event(Gori::Store::FlowEvent.new(newest, :inserted), store)
        view.selected_id.should eq(newest)
      end
    ensure
      Gori::Settings.history_list_order = prev
    end
  end

  it "holds a following cursor through a filtered list's reload" do
    with_store do |store|
      add_flow(store, "GET", "/hit/1", 200)
      looked_at = add_flow(store, "GET", "/hit/2", 200)
      view = HistoryView.new
      held = true
      view.cursor_hold = -> { held }
      view.set_query("path:/hit")
      view.reload(store)
      view.selected_id.should eq(looked_at)
      arrived = add_flow(store, "GET", "/hit/3", 200)
      view.on_event(Gori::Store::FlowEvent.new(arrived, :inserted), store)
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_true
      view.rows.first.id.should eq(arrived)
      view.selected_id.should eq(looked_at)
      view.follow?.should be_true
    end
  end

  it "preserves the menu target when new matches push it off the filtered page" do
    with_store do |store|
      selected = add_flow(store, "GET", "/match/original")
      view = HistoryView.new
      held = false
      view.cursor_hold = -> { held }
      view.set_query("path:/match")
      view.reload(store)
      view.selected_id.should eq(selected)

      held = true
      HistoryView::PAGE.times do |i|
        id = add_flow(store, "GET", "/match/#{i}")
        view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
      end
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_true
      view.selected_id.should eq(selected)

      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_false
      held = false
      view.flush_filter(store).should be_true
      view.selected_id.should eq(store.max_flow_id)
      view.rows.size.should eq(HistoryView::PAGE)
    end
  end

  it "preserves the menu target when a captured response removes it from the filter" do
    with_store do |store|
      other = add_flow(store, "GET", "/other", 200)
      selected = add_flow(store, "GET", "/selected", 200)
      view = HistoryView.new
      held = false
      view.cursor_hold = -> { held }
      view.set_query("status:200")
      view.reload(store)
      view.selected_id.should eq(selected)

      held = true
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: selected, status: 201, head: "HTTP/1.1 201 Created\r\n\r\n".to_slice))
      view.on_event(Gori::Store::FlowEvent.new(selected, :updated), store)
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_true
      view.selected_id.should eq(selected)

      held = false
      sleep HistoryView::FILTER_FLUSH_INTERVAL
      view.flush_filter(store).should be_true
      view.selected_id.should eq(other)
    end
  end

  it "preserves the held selection on a retry after a failed filtered refresh" do
    with_store do |store|
      other = add_flow(store, "GET", "/other", 200)
      selected = add_flow(store, "GET", "/selected", 200)
      view = HistoryView.new
      held = false
      view.cursor_hold = -> { held }
      view.set_query("status:200")
      view.reload(store)

      held = true
      view.prepare_search(store)
      view.apply_search(HistoryView::SearchResult.new([] of Gori::Store::FlowRow,
        nil, false, nil, error: "temporary search failure"))
      view.selected_id.should eq(selected)

      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: selected, status: 201, head: "HTTP/1.1 201 Created\r\n\r\n".to_slice))
      view.reload(store)
      view.selected_id.should eq(selected)

      held = false
      view.reload(store)
      view.selected_id.should eq(other)
    end
  end

  it "reports at_top? (drives the ↑-at-top → tab-bar focus flow)" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.at_top?.should be_true # newest is selected at the top (follow)
      view.move(1)
      view.at_top?.should be_false
      view.move(-1)
      view.at_top?.should be_true
    end
  end

  it "moves the selection and disengages follow" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.follow?.should be_true
      view.move(1) # down toward older — newest-first, so this disengages follow
      view.follow?.should be_false
      view.selected_id.should_not be_nil
    end
  end

  it "renders the traffic list with method/path/status columns" do
    with_store do |store|
      add_flow(store, "GET", "/search", 200, "application/json; charset=utf-8")
      add_flow(store, "POST", "/orders", 500)
      view = HistoryView.new
      view.reload(store)

      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("METHOD").should be_true
      backend.contains?("STA").should be_true  # status column header (3-wide, sized to the code)
      backend.contains?("TYPE").should be_true # MIME column header
      backend.contains?("json").should be_true # application/json → compact "json" (params dropped)
      backend.contains?("GET").should be_true
      backend.contains?("/search").should be_true
      backend.contains?("500").should be_true
    end
  end

  it "normalizes absolute-form targets to origin-form and shows host + proto columns" do
    with_store do |store|
      # plaintext forward-proxy requests are captured absolute-form (the truth)
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "www.hahwul.com", port: 80,
        method: "GET", target: "http://www.hahwul.com/about", http_version: "HTTP/1.1",
        head: "GET http://www.hahwul.com/about HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      view = HistoryView.new
      view.reload(store)

      backend = MemoryBackend.new(120, 6)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 6))
      backend.contains?("PROTO").should be_true
      backend.contains?("HOST").should be_true
      backend.contains?("www.hahwul.com").should be_true # host column
      backend.contains?("/about").should be_true         # origin-form path
      backend.contains?("http://").should be_false       # absolute-form stripped from the list
    end
  end

  it "drops trailing columns on a narrow pane without clobbering PATH or overflowing" do
    with_store do |store|
      add_flow(store, "GET", "/search", 200, "application/json")
      view = HistoryView.new
      view.reload(store)

      # production-like inset (rect.x=3) at a 65-col terminal: STA stays, TYPE/SIZE/DUR
      # drop, and PATH must remain legible — not collapsed to "/" or overwritten ("PSTA").
      backend = MemoryBackend.new(65, 8)
      view.render_list(Screen.new(backend), Rect.new(3, 0, 59, 8))
      backend.contains?("STA").should be_true
      backend.contains?("PATH").should be_true    # header intact
      backend.contains?("PSTA").should be_false   # STA did not overwrite the PATH header
      backend.contains?("/search").should be_true # PATH value not squeezed to a bare "/"
    end
  end

  describe "the SRC column" do
    it "prints the tool tag, and PROXY for traffic a client sent" do
      with_store do |store|
        add_sourced_flow(store, "/captured", Gori::FlowSource::Kind::Proxy)
        add_sourced_flow(store, "/resent", Gori::FlowSource::Kind::Repeater,
          Gori::FlowSource::Surface::Tui, "7")
        view = HistoryView.new
        view.reload(store)

        backend = MemoryBackend.new(120, 8)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 8))
        backend.contains?("SRC").should be_true
        backend.contains?("PROXY").should be_true
        backend.contains?("RPTR").should be_true
      end
    end

    it "draws an unrecorded provenance as — rather than claiming PROXY" do
      # A row from a project captured before V17. Guessing `proxy` here is the whole failure
      # this column exists to prevent, and the list is where the guess would be seen.
      path = File.tempname("gori-hv-nullsrc", ".db")
      begin
        store = Gori::Store.open(path)
        id = add_sourced_flow(store, "/legacy", Gori::FlowSource::Kind::Proxy)
        store.close
        DB.open("sqlite3:#{path}") { |db| db.exec("UPDATE flows SET source = NULL WHERE id = ?", id) }

        store = Gori::Store.open(path)
        begin
          view = HistoryView.new
          view.reload(store)
          backend = MemoryBackend.new(120, 8)
          view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 8))
          backend.contains?("PROXY").should be_false
          backend.contains?("—").should be_true
        ensure
          store.close
        end
      ensure
        File.delete?(path)
        File.delete?("#{path}-wal")
        File.delete?("#{path}-shm")
      end
    end

    it "survives every other cluster column on the way down to a narrow pane" do
      # SRC is granted FIRST in the right cluster, so it is the LAST to drop: a marker that
      # falls off a narrow terminal is a marker that lets someone screenshot a Repeater send
      # as if it were captured traffic. DUR goes first, then SIZE, then TYPE.
      with_store do |store|
        add_sourced_flow(store, "/resent", Gori::FlowSource::Kind::Repeater)
        view = HistoryView.new
        view.reload(store)

        widths = (48..120).step(2).to_a.reverse
        seen = {} of Int32 => Array(String)
        widths.each do |w|
          backend = MemoryBackend.new(w, 8)
          view.render_list(Screen.new(backend), Rect.new(0, 0, w, 8))
          seen[w] = %w[SRC TYPE SIZE DUR].select { |h| backend.contains?(h) }
        end
        # THE invariant, and the one worth pinning rather than a magic width: no column granted
        # after SRC can be on screen while SRC is not. Reordering the grants breaks this, which
        # is the only way the marker could start falling off before the columns it outranks.
        #
        # NOT full monotonicity across the sweep: DUR's span is 6 and TYPE/SIZE's is 7, so a pane
        # with exactly 6 spare columns affords DUR and refuses the two beside it. That predates
        # this column and is left alone here.
        seen.each_value do |present|
          present.should contain("SRC") unless present.empty?
        end
        seen[120].should eq(%w[SRC TYPE SIZE DUR])
        # The narrowest pane that still affords a cluster column affords SRC and nothing else.
        widths.map { |w| seen[w] }.reject(&.empty?).last.should eq(%w[SRC])
      end
    end

    it "spells the source out in the detail pane, where five cells are not the budget" do
      with_store do |store|
        add_sourced_flow(store, "/resent", Gori::FlowSource::Kind::Repeater,
          Gori::FlowSource::Surface::Tui, "7")
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true

        backend = MemoryBackend.new(100, 17) # row 16 is the pane's bottom border
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        backend.contains?("sent by gori — repeater (tui) #7").should be_true
        # In the FOOTER strip under the text, not spliced after the request bytes: the pane
        # is the wire's bytes, and a copy of the pane must not carry gori's sentence with them.
        view.detail_copy_all.should_not contain("sent by gori")
        rows = (0...17).map { |y| backend.row(y) }
        note_y = rows.index!(&.includes?("sent by gori"))
        note_y.should eq(15)                      # the strip's one row, the pane's last
        rows[note_y - 1].should start_with("───") # its divider
        rows[16].should contain("req ")           # the stats ride the border under it
      end
    end

    # #1237: a short-circuited proxy flow names the rule that answered it, which outlives
    # that rule being edited or deleted.
    it "names the rule that answered a short-circuited flow" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/static/app.js", http_version: "HTTP/1.1",
          head: "GET /static/app.js HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          short_circuited: true, source: Gori::FlowSource::Kind::Proxy,
          source_ref: "project rule #4 · dir app.js"))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        backend = MemoryBackend.new(100, 16)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        backend.contains?("answered by gori — project rule #4 · dir app.js").should be_true
      end
    end

    it "says nothing about a proxy capture, which is the norm" do
      with_store do |store|
        add_sourced_flow(store, "/captured", Gori::FlowSource::Kind::Proxy)
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true

        backend = MemoryBackend.new(100, 16)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        backend.contains?("sent by gori").should be_false
      end
    end

    it "names an import by its FILE, not as an id it is not" do
      with_store do |store|
        add_sourced_flow(store, "/webhook", Gori::FlowSource::Kind::Import, nil, "acme.har")
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true

        backend = MemoryBackend.new(100, 16)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        # "read in by", not "sent by": gori never put this on a wire.
        backend.contains?("read in by gori — import · acme.har").should be_true
      end
    end
  end

  describe "detail footer strip" do
    # `200 · HTTP/1.1 · req 37B · res 22B · 1.2ms · text/plain · <time>` on the pane's bottom
    # border, and gori's own sentences (provenance, advisories) in a strip above it, one per
    # row, when there are any. Burp's message editor keeps the same facts in a status bar
    # under the pane; before this they were either five abbreviated cells up in the list or
    # absent from the drill-in altogether.
    it "spells the exchange's facts on the border under every pane" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/facts", http_version: "HTTP/1.1",
          head: "GET /facts HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n".to_slice,
          body: "hello".to_slice, content_type: "text/plain; charset=utf-8", duration_us: 1_234_i64))
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true

        backend = MemoryBackend.new(100, 17) # row 16 is the pane's bottom border
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        rows = (0...17).map { |y| backend.row(y) }
        stats_y = rows.index!(&.includes?("req "))
        stats = rows[stats_y]
        stats.should contain("200 · HTTP/1.1")
        stats.should contain("res ")
        stats.should contain("1.2ms")
        stats.should contain("text/plain") # the essence, without the charset parameter
        stats.should_not contain("charset")
        # On the border, not in the pane: a proxy capture has no provenance sentence, so there
        # is no strip at all and the text keeps every row down to the pane's last.
        stats_y.should eq(16)
        rows[15].should_not start_with("───")
        # Same border under the RESPONSE pane.
        view.detail_pane_advance(1)
        backend2 = MemoryBackend.new(100, 17)
        view.render_detail(Screen.new(backend2), Rect.new(0, 0, 100, 16))
        backend2.row(stats_y).should contain("200 · HTTP/1.1")
        # …and none of it is in the pane's text (a copy is the bytes, not the readout).
        view.detail_copy_all.should_not contain("req ")
      end
    end

    it "reads — for size and latency until the response lands" do
      with_store do |store|
        add_flow(store, "GET", "/pending")
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        backend = MemoryBackend.new(100, 17)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        rows = (0...17).map { |y| backend.row(y) }
        stats = rows.find!(&.includes?("req "))
        stats.should contain("··· · HTTP/1.1")
        stats.should contain("res — · —")
      end
    end

    it "takes its rows out of the text rect the click hit-test walks" do
      with_store do |store|
        add_sourced_flow(store, "/resent", Gori::FlowSource::Kind::Repeater,
          Gori::FlowSource::Surface::Tui, "7")
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        inner = Rect.new(0, 0, 100, 16)
        # 16 rows − strip − mode row = 14; the strip is divider + provenance = 2 (the stats
        # are on the border and take none).
        body = view.detail_text_rect(inner).not_nil!
        body.y.should eq(2)
        body.h.should eq(12)
        # Too short to keep three text rows under the strip → the strip is dropped whole,
        # and the hit-test rect grows back to match what is drawn.
        short = Rect.new(0, 0, 100, 6)
        view.detail_text_rect(short).not_nil!.h.should eq(4)
        backend = MemoryBackend.new(100, 6)
        view.render_detail(Screen.new(backend), short)
        backend.contains?("sent by gori").should be_false
      end
    end
  end

  it "shows captured WebSocket messages in the detail view" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, "hello".to_slice)
      store.insert_ws_message(id, "in", 1, "world".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE (the handshake) -> MESSAGES

      backend = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("MESSAGES").should be_true
      backend.contains?("hello").should be_true
      backend.contains?("world").should be_true
    end
  end

  # #1630: a frame gori injected is real traffic, so it is shown, marked: `⇢`/`⇠` and
  # `[injected]` in the accent colour. A peer's row keeps its plain arrow and colour.
  it "marks an injected WebSocket message and leaves a peer's alone" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, "hello".to_slice)
      store.insert_ws_message(id, "out", 1, "kick".to_slice, origin: Gori::Store::WsMessage::ORIGIN_GORI)
      store.insert_ws_message(id, "in", 1, "fake".to_slice, origin: Gori::Store::WsMessage::ORIGIN_GORI)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE -> MESSAGES

      backend = MemoryBackend.new(80, 14)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 14))
      rows = (0...14).map { |y| backend.row(y) }
      peer = rows.index!(&.includes?("→ hello"))
      rows[peer].should_not contain("[injected]")
      backend.fg_at(rows[peer].index!("hello"), peer).should_not eq(Theme.accent)
      mine = rows.index!(&.includes?("⇢ kick  [injected]"))
      backend.fg_at(rows[mine].index!("kick"), mine).should eq(Theme.accent)
      rows.any?(&.includes?("⇠ fake  [injected]")).should be_true
    end
  end

  # The socket's open marker (#1630) is asked of the injected predicate, which the shell points at
  # `Proxy::WS::Live`: the FLOWS row gets `●` beside WS, the drill-in footer `● open`.
  it "marks a socket the proxy still holds open, and only that one" do
    with_store do |store|
      open_id = add_flow(store, "GET", "/live", 101)
      add_flow(store, "GET", "/gone", 101)
      [open_id, open_id + 1].each { |id| store.insert_ws_message(id, "out", 1, "x".to_slice) }

      view = HistoryView.new
      view.ws_open = ->(id : Int64) { id == open_id }
      view.reload(store)
      backend = MemoryBackend.new(100, 10)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 10))
      rows = (0...10).map { |y| backend.row(y) }
      rows.find!(&.includes?("/live")).should contain("WS ●")
      rows.find!(&.includes?("/gone")).should_not contain("●")

      {open_id => true, open_id + 1 => false}.each do |id, shown|
        view.open_detail_id(id, store).should be_true
        backend = MemoryBackend.new(100, 16)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
        backend.contains?("● open").should eq(shown)
      end
    end
  end

  # The socket transcript used to be RENDERED IN the :response slot, relabelled MESSAGES — so
  # the handshake response head had no pane at all and the server's half of the negotiation
  # (Sec-WebSocket-Protocol, Sec-WebSocket-Extensions: permessage-deflate, a Set-Cookie issued
  # on the upgrade) was unreachable in the TUI. `gori run show` printed it under its own
  # heading the whole time, which is the parity break: the headless surface carried evidence
  # the interactive one had deleted.
  it "keeps the WebSocket handshake RESPONSE reachable beside the MESSAGES transcript" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/ws", http_version: "HTTP/1.1",
        head: "GET /ws HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 101,
        head: ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" \
               "Sec-WebSocket-Protocol: graphql-transport-ws\r\n" \
               "Sec-WebSocket-Extensions: permessage-deflate\r\n\r\n").to_slice))
      store.insert_ws_message(id, "out", 1, "hello".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      # Both chips are on the strip, and they are two different words.
      strip = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(strip), Rect.new(0, 0, 120, 12))
      strip.contains?("RESPONSE").should be_true
      strip.contains?("MESSAGES").should be_true

      view.toggle_pane # REQUEST -> RESPONSE: the handshake the server answered with
      res = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(res), Rect.new(0, 0, 120, 12))
      res.contains?("101 Switching Protocols").should be_true
      res.contains?("permessage-deflate").should be_true
      res.contains?("graphql-transport-ws").should be_true
      res.contains?("hello").should be_false # the transcript is the NEXT pane, not this one

      view.toggle_pane # RESPONSE -> MESSAGES: the frames, and not the handshake bytes
      msg = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(msg), Rect.new(0, 0, 120, 12))
      msg.contains?("hello").should be_true
      msg.contains?("permessage-deflate").should be_false
    end
  end

  # The half of the split that no other spec walks: on a socket flow the RESPONSE pane is an
  # ordinary captured head again, so the controls a captured head has must be live on it. Pinned
  # because every other WebSocket spec toggles straight past RESPONSE to MESSAGES — reinstating
  # the old `:response`-is-a-log-pane behaviour would leave the whole suite green.
  it "gives the WebSocket handshake RESPONSE the controls any captured head has" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, "hello".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # REQUEST -> RESPONSE

      # ^X dumps the handshake's own bytes (a log pane refuses the toggle outright).
      view.toggle_detail_hex
      hex = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(hex), Rect.new(0, 0, 120, 12))
      hex.contains?("48 54 54 50").should be_true # "HTTP" in the hex column
      hex.contains?("HEX").should be_true
      view.toggle_detail_hex

      # …and copy-as offers the response variants, not the empty list a transcript gets.
      title, opts = view.detail_copy_as_menu
      title.should eq("COPY RESPONSE AS")
      opts.should_not be_empty

      # MESSAGES, one pane over, still refuses both: its bytes are not response_body.
      view.toggle_pane
      view.toggle_detail_hex
      msg = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(msg), Rect.new(0, 0, 120, 12))
      msg.contains?("hello").should be_true   # still the transcript, not a hex dump
      msg.contains?("^X:hex").should be_false # …and the strip no longer advertises the key
      view.detail_copy_as_menu[1].should be_empty
    end
  end

  # `b` used to relabel the strip RAW and light ` b:raw ` on the MESSAGES pane while
  # `reveal_lines` handed back nil — the chip row claiming a mode the body was not in.
  it "does not claim reveal-whitespace on a pane that has no raw bytes" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, "hello".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE -> MESSAGES
      view.reveal = true

      backend = MemoryBackend.new(120, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 12))
      backend.contains?("b:raw").should be_false
      backend.contains?("hello").should be_true
    end
  end

  # A text-opcode frame is text because the PEER said so, and a capture is free to hold one
  # whose payload is not valid UTF-8. `wrap` is the seam that scrubs the whole pane, and this
  # pins the property rather than the mechanism: raw invalid bytes must reach neither the
  # width/search math nor the clipboard, wherever the scrub ends up living.
  it "scrubs a text frame whose captured payload is not valid UTF-8" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "in", 1, Bytes[0x68, 0x69, 0xff, 0xfe, 0x21]) # "hi", two bad bytes, "!"

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE -> MESSAGES

      backend = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("hi\uFFFD\uFFFD!").should be_true
      view.detail_copy_all.valid_encoding?.should be_true
    end
  end

  # The MESSAGES pane was the last of three renderers of the same rows, and the only one that
  # showed none of V7's frame shape: `gori run show` printed `[PING] hb` and
  # `[CLOSE] 1000 session expired`, the Repeater transcript printed the same through
  # `shape_label`, and this pane printed `«binary 2b»` for both. What an operator reads while
  # working a socket was the surface that could not tell a heartbeat from a teardown.
  it "names a control frame, a fragmented message and a masking violation in MESSAGES" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      # §5.1 says a client frame MUST be masked, so `masked: false` outbound is the violation
      # worth a word — and the same flag inbound is the norm, which is why it is not one.
      store.insert_ws_message(id, "out", 1, "subscribe".to_slice,
        shape: Gori::Store::WsShape.new(masked: false))
      store.insert_ws_message(id, "in", 1, "reassembled".to_slice,
        shape: Gori::Store::WsShape.new(frames: 3))
      store.insert_ws_message(id, "out", 9, "hb".to_slice)
      # §5.5.1: two bytes of status code, then the reason.
      store.insert_ws_message(id, "in", 8, Bytes[0x03, 0xE8] + "session expired".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE -> MESSAGES

      backend = MemoryBackend.new(120, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 16))
      backend.contains?("[UNMASKED] subscribe").should be_true
      backend.contains?("[3 frames] reassembled").should be_true
      backend.contains?("[PING] hb").should be_true
      backend.contains?("[CLOSE] 1000 session expired").should be_true
    end
  end

  # `Proto` is the single source of truth the PROTO column and the QL `proto:` filter both
  # defer to, and it read only the RESPONSE's content type — so a gRPC call showed as GRPC
  # exactly when it SUCCEEDED. A still-Pending one, and one answered by a proxy's `text/html`
  # 502, both printed HTTPS, and those are the rows an operator is scanning for.
  it "prints GRPCS for a gRPC call the response never confirmed" do
    with_store do |store|
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "POST", target: "/svc/M", http_version: "HTTP/2",
        head: "POST /svc/M HTTP/2\r\nHost: api.test\r\nContent-Type: application/grpc\r\n\r\n".to_slice,
        body: nil, source: Gori::FlowSource::Kind::Proxy))
      view = HistoryView.new
      view.reload(store)

      backend = MemoryBackend.new(120, 6)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 6))
      backend.contains?("GRPCS").should be_true
    end
  end

  # Every decode pane is keyed on a request or response BODY, and a 101 flow has neither — its
  # bytes live in the ws_messages table. So a GraphQL SUBSCRIPTION, which is how every real
  # GraphQL subscription runs, showed up as raw JSON in MESSAGES with no GRAPHQL pane offered
  # at all: the same "gori did not notice this is GraphQL" the HTTP side had, one transport over.
  it "offers the GRAPHQL pane for a subscription carried in WebSocket frames" do
    with_store do |store|
      id = add_flow(store, "GET", "/graphql", 101)
      store.insert_ws_message(id, "out", 1, %({"type":"connection_init","payload":{}}).to_slice)
      store.insert_ws_message(id, "out", 1,
        (%({"id":"1","type":"subscribe","payload":{"operationName":"OnMessage",) +
         %("query":"subscription OnMessage { messageAdded { id } }"}})).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane } # REQUEST → RESPONSE → MESSAGES → GRAPHQL (the pane list gained it)

      backend = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
      backend.contains?("operation over websocket").should be_true
      backend.contains?("frame #2 subscribe id=1").should be_true
      backend.contains?("messageAdded").should be_true
    end
  end

  it "picks up a new subscription frame while reusing the previous operation" do
    with_store do |store|
      id = add_flow(store, "GET", "/graphql", 101)
      store.insert_ws_message(id, "out", 1,
        %({"id":"1","type":"subscribe","payload":{"query":"subscription A { a }"}}).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane } # REQUEST → RESPONSE → MESSAGES → GRAPHQL

      backend = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
      backend.contains?("subscription A").should be_true
      first_query = view.@detail_graphql_ws.first.op.query

      # A second operation arrives; a refresh poke must rebuild the transcript pane.
      store.insert_ws_message(id, "out", 1,
        %({"id":"2","type":"subscribe","payload":{"query":"subscription B { b }"}}).to_slice)
      view.refresh_detail(store)
      view.@detail_graphql_ws.first.op.query.same?(first_query).should be_true

      backend2 = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend2), Rect.new(0, 0, 100, 16))
      backend2.contains?("subscription A").should be_true
      backend2.contains?("subscription B").should be_true
      backend2.contains?("2 operations over websocket").should be_true
    end
  end

  it "does not offer a GRAPHQL pane for a socket carrying ordinary JSON" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, %({"type":"search","payload":{"query":"shoes"}}).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      # Only REQUEST, RESPONSE and MESSAGES exist, so three toggles come back to REQUEST — a
      # GRAPHQL pane would have made this land somewhere else and would print its header.
      4.times do
        view.toggle_pane
        backend = MemoryBackend.new(100, 12)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
        backend.contains?("operation over websocket").should be_false
      end
    end
  end

  # …and the SAME hole for every other real-time framing: a Socket.IO event rode as
  # `42["chat",{…}]` in MESSAGES, with the event name — the thing an operator enumerates —
  # spelled inside an envelope no pane read.
  it "offers a pane named after the framing a transcript carries" do
    with_store do |store|
      id = add_flow(store, "GET", "/socket.io/", 101)
      store.insert_ws_message(id, "in", 1, %(0{"sid":"lv_VI97","pingInterval":25000}).to_slice)
      store.insert_ws_message(id, "out", 1, %(42["chat message",{"room":"general"}]).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane } # REQUEST → RESPONSE → MESSAGES → SOCKET.IO

      backend = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
      # The chip names the FRAMING, not gori's module — that is what an operator looks for.
      backend.contains?("SOCKET.IO").should be_true
      backend.contains?("2 frames · Socket.IO · chat message").should be_true
      backend.contains?("frame #2 socketio event chat message").should be_true
      backend.contains?(%({"room":"general"})).should be_true
    end
  end

  # Same growing source as the GRAPHQL pane, so the same count-keyed cache — and the same
  # obligation to invalidate rather than go stale.
  it "picks up a new Socket.IO event on refresh" do
    with_store do |store|
      id = add_flow(store, "GET", "/socket.io/", 101)
      store.insert_ws_message(id, "out", 1, %(42["join",{"room":"a"}]).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane }

      backend = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
      backend.contains?("event join").should be_true

      store.insert_ws_message(id, "out", 1, %(42["leave",{"room":"a"}]).to_slice)
      view.refresh_detail(store)

      backend2 = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend2), Rect.new(0, 0, 100, 16))
      backend2.contains?("event join").should be_true
      backend2.contains?("event leave").should be_true
    end
  end

  it "shows a single cap notice for a valid STOMP batch and counts only the displayed records" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      n = Gori::WsProto::MAX_RECORDS
      store.insert_ws_message(id, "in", 1, ("RECEIPT\nreceipt-id:1\n\n\0" * (n + 1)).to_slice)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane }
      backend = MemoryBackend.new(100, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 16))
      backend.contains?("#{n} frames (cap reached) · STOMP").should be_true
      backend.contains?("frame #1 stomp RECEIPT").should be_true
    end
  end

  # `WsProto.primary` MOVES as a socket talks — a SockJS session whose first strong frame is
  # the wrapper reads SOCKJS until a carried frame arrives. The chip label places every chip to
  # its right, so one that changes width mid-session walks the mode chips out from under a
  # pointer already travelling to one: the same hazard MESSAGES refuses a live `(N)` count for.
  it "holds the framing chip's label steady as the socket keeps talking" do
    with_store do |store|
      id = add_flow(store, "GET", "/sockjs/187/abc/websocket", 101)
      store.insert_ws_message(id, "in", 1, ("a" + ["plain text"].to_json).to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      3.times { view.toggle_pane }

      backend = MemoryBackend.new(120, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 16))
      backend.contains?("SOCKJS").should be_true

      # A carried Socket.IO frame arrives: the pane's summary names it — that line is the live
      # answer — while the chip keeps the width it was drawn with.
      store.insert_ws_message(id, "out", 1, ("a" + [%(42["chat",{}])].to_json).to_slice)
      view.refresh_detail(store)

      after = MemoryBackend.new(120, 16)
      view.render_detail(Screen.new(after), Rect.new(0, 0, 120, 16))
      after.contains?("SOCKJS").should be_true
      after.contains?("SOCKET.IO").should be_false
      after.contains?("Socket.IO + SockJS").should be_true
      after.contains?("event chat").should be_true
    end
  end

  # `store.ws_messages(id, DETAIL_LOG_CAP)` returns the LAST N rows, so once a live socket
  # passes that mark the row COUNT pins at the cap while the window's contents keep sliding.
  # A count-keyed cache stops invalidating there for the rest of the socket's life, freezing
  # both transcript-derived panes on frames that have scrolled out of the window — so the key
  # carries the newest row id too. Needs a full window to reproduce; 10k inserts cost ~0.3s.
  it "rebuilds the transcript panes when the window slides without changing size" do
    with_store do |store|
      id = add_flow(store, "GET", "/socket.io/", 101)
      HistoryView::DETAIL_LOG_CAP.times do |i|
        store.insert_ws_message(id, "out", 1, %(42["evt#{i.to_s.rjust(5, '0')}",{}]).to_slice)
      end

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane }
      view.render_detail(Screen.new(MemoryBackend.new(120, 16)), Rect.new(0, 0, 120, 16))
      rows = view.@detail_ws.not_nil!
      retained_line = view.@ws_message_lines.not_nil![1]

      view.refresh_detail(store).should be_true
      view.@detail_ws.not_nil!.same?(rows).should be_true
      view.toggle_pane # MESSAGES → SOCKET.IO

      backend = MemoryBackend.new(120, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 16))
      backend.contains?("evt00000").should be_true

      # One more frame: the window slides off the oldest row, and its SIZE does not move.
      store.insert_ws_message(id, "out", 1, %(42["evtLAST",{}]).to_slice)
      view.refresh_detail(store)
      view.@detail_ws.not_nil!.first.payload.to_unsafe.should eq(rows[1].payload.to_unsafe)
      view.@ws_message_lines.not_nil!.first.same?(retained_line).should be_true
      view.@ws_message_lines.not_nil!.size.should eq(HistoryView::DETAIL_LOG_CAP)

      after = MemoryBackend.new(120, 16)
      view.render_detail(Screen.new(after), Rect.new(0, 0, 120, 16))
      after.contains?("evt00000").should be_false # the pane moved with the window…
      after.contains?("evt00001").should be_true  # …instead of freezing on what scrolled out
    end
  end

  it "offers no framing pane for a socket carrying ordinary JSON" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101)
      store.insert_ws_message(id, "out", 1, %({"type":"search","query":"shoes"}).to_slice)
      store.insert_ws_message(id, "out", 1, "2".to_slice) # a lone digit is not Socket.IO

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      4.times do
        view.toggle_pane
        backend = MemoryBackend.new(100, 12)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
        backend.contains?("SOCKET.IO").should be_false
      end
    end
  end

  it "renders the breadcrumb on the detail's top frame border (framed path)" do
    with_store do |store|
      add_flow(store, "GET", "/api", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 16)
      screen = Screen.new(backend)
      # Render via the real framed path so inner.y - 1 lands on the drawn top border
      # (existing detail specs render at rect.y == 0, where the marker is correctly skipped).
      BodyChrome.framed(screen, Rect.new(0, 0, 80, 16), true) do |inner|
        view.render_detail(screen, inner, focused: true)
      end
      row = backend.row(0)
      # Names WHERE you are, WHICH row of it, and WHAT is open — the three facts the old
      # ` ‹ list ` marker left off, and the reason the drill-in read as a different screen.
      row.includes?("‹ HISTORY").should be_true
      row.should contain("1/1 · Flow ID #{view.detail_flow_id} · GET")
    end
  end

  it "puts the list rail over the detail and moves the crumb onto its divider" do
    with_store do |store|
      5.times { |i| add_flow(store, "GET", "/api/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.move(2) # land mid-list so the rail has a neighbour on either side
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(90, 30)
      screen = Screen.new(backend)
      inner = uninitialized Rect
      BodyChrome.framed(screen, Rect.new(0, 0, 90, 30), true) do |i|
        inner = i
        view.render_drill(screen, i, true, false)
      end

      # The rail sits at the top of the interior, with the open row wearing the list's own
      # cursor gutter — that glyph is what makes it read as the list rather than a new widget.
      rail = view.rail_rect(inner).not_nil!
      backend.row(rail.y + 1).includes?("▎").should be_true
      # …and the crumb rides the rail's DIVIDER, not the card's top border, so the two
      # derivations (render + hit-test) cannot drift apart.
      backend.row(rail.bottom).includes?("‹ HISTORY").should be_true
      backend.row(0).includes?("‹ HISTORY").should be_false
      # The rail's lit row, directly above, already names the open flow: the crumb keeps to
      # where you are and how to step, and does not print the request a second time.
      backend.row(rail.bottom).should contain("‹ HISTORY · 3/5 · Flow ID #{view.detail_flow_id} ─")
      view.detail_crumb.not_nil!.subject.should be_empty
      # The hit-test rect is the one the detail was drawn into.
      view.detail_body_rect(inner).y.should eq(rail.bottom + 1)
    end
  end

  it "anchors the rail and the crumb on the OPEN flow, not on the list cursor" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/api/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.move(2)
      view.open_detail(store).should be_true
      opened = view.detail_flow_id

      # Live capture under follow (the default) snaps the LIST cursor to the newest row while
      # the drill-in stays on its own flow — the divergence `history_target_flow_id` warns
      # every detail verb about. Everything the drill-in draws has to follow the DETAIL.
      view.select_row(0)
      view.selected_index.should eq(0)
      view.detail_flow_id.should eq(opened)
      view.detail_row_index.should eq(2)
      view.detail_crumb.not_nil!.pos.should eq("3/3")
      view.detail_crumb.not_nil!.text.should contain("3/3 · Flow ID #{opened} · GET")
      # …including the band: the row it lands on is the one the crumb names, not the cursor's.
      view.rail_rows[view.rail_cursor].text.should eq(view.detail_crumb.not_nil!.subject)
    end
  end

  it "has no rail and no position when the open flow is not in the filtered list" do
    with_store do |store|
      add_flow(store, "GET", "/keep", 200)
      other = add_flow(store, "GET", "/hidden", 200)
      view = HistoryView.new
      view.reload(store)
      # A deep link (Issues/Sitemap/Discover/link jump) can open a flow the filter excludes;
      # `open_detail_id` leaves @selected alone there, so there is no row to anchor on.
      view.open_detail_id(other, store).should be_true
      view.set_query("path:/keep")
      view.reload(store)
      view.detail_row_index.should be_nil
      view.rail_count.should eq(0)
      view.detail_crumb.not_nil!.pos.should be_nil
      view.detail_crumb.not_nil!.text.should contain("‹ HISTORY · Flow ID #{other} · GET")
    end
  end

  it "returns to the hit on close when in the list, and disables follow without tail snap when not" do
    with_store do |store|
      id1 = add_flow(store, "GET", "/first", 200)
      add_flow(store, "GET", "/second", 200)
      add_flow(store, "GET", "/third", 200)
      hidden = add_flow(store, "GET", "/hidden", 404)

      view = HistoryView.new
      view.reload(store)
      view.follow?.should be_true

      # 1. When the hit is in the list:
      idx1 = view.rows.index { |r| r.id == id1 }.not_nil!
      view.open_detail_id(id1, store).should be_true
      view.follow?.should be_false
      view.selected.should eq(idx1)
      view.close_detail
      view.selected.should eq(idx1)
      view.follow?.should be_false

      # 2. When the hit is not in the filtered list:
      view.set_query("status:200")
      view.reload(store)
      view.open_detail_id(hidden, store).should be_true
      view.follow?.should be_false
      view.close_detail
      view.follow?.should be_false
      view.selected.should be <= 2
    end
  end

  it "keeps the whole interior for the detail when the pane is too short for a rail" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/api/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 16)
      screen = Screen.new(backend)
      inner = uninitialized Rect
      BodyChrome.framed(screen, Rect.new(0, 0, 80, 16), true) do |i|
        inner = i
        view.render_drill(screen, i, true, false)
      end
      view.rail_rect(inner).should be_nil
      view.detail_body_rect(inner).should eq(inner)
      # With no rail the crumb is the ONLY thing naming where you are, so it must still be up,
      # subject and all.
      backend.row(0).includes?("‹ HISTORY").should be_true
      view.detail_crumb.not_nil!.subject.should_not be_empty
    end
  end

  it "detail_at_top? tracks the caret so ↑ escapes to the tab bar only at the very top" do
    with_store do |store|
      add_flow(store, "GET", "/api", 200) # multi-line request head → caret can move
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      view.detail_at_top?.should be_true # fresh open → caret on row 0
      view.scroll_detail(1)              # caret down one line
      view.detail_at_top?.should be_false
      view.scroll_detail(-1) # back to row 0
      view.detail_at_top?.should be_true
    end
  end

  # Was: "hscroll_detail scrolls a long response body line sideways into view (shift+←/→)".
  # There is no sideways any more — the detail's req/res panes soft-wrap, so the tail of a
  # long line is on the next row with nothing to chase it with. What is still under test is
  # the same requirement the h-scroll spec encoded: BOTH ends of an over-wide line must be
  # reachable, and now they are visible at once.
  it "wraps a long response body line so both ends are on screen without scrolling" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/api", http_version: "HTTP/1.1",
        head: "GET /api HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: ("HEAD" + ("." * 100) + "TAIL").to_slice, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      rect = Rect.new(0, 0, 80, 16)
      backend = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(backend), rect)
      backend.contains?("HEAD").should be_true
      backend.contains?("TAIL").should be_true # on a continuation row, not clipped away
      # …and on DIFFERENT rows: the tail wrapped rather than being squeezed onto one line.
      head_y = (0...16).find { |y| backend.row(y).includes?("HEAD") }.not_nil!
      tail_y = (0...16).find { |y| backend.row(y).includes?("TAIL") }.not_nil!
      tail_y.should be > head_y
    end
  end

  it "^G go-to-line in the detail view also moves the caret (not just the scroll)" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/api", http_version: "HTTP/1.1",
        head: "GET /api HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: "LINE1\nLINE2\nLINE3\nİ TOKEN".to_slice, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane                                # request -> response
      line3 = view.detail_search_lines("LINE3").first # 0-based row of the body's 3rd line

      view.detail_search_hits("token").should eq([{line3 + 1, 2}])
      view.goto_detail_line(line3 + 1) # 1-based
      view.detail_copy_text.should eq("LINE3")
      view.detail_move(-1, 0) # ↑ should step to LINE2, not jump from a stale pre-goto caret
      view.detail_copy_text.should eq("LINE2")
    end
  end

  it "copies the WHOLE detail pane when nothing is selected (not just the caret's line)" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/api", http_version: "HTTP/1.1",
        head: "GET /api HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: "LINE1\nLINE2\nLINE3\nLINE4".to_slice, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      view.detail_selection?.should be_false
      all = view.detail_copy_all
      # Every body line, in order — the pane, not the row the caret happens to sit on.
      %w[LINE1 LINE2 LINE3 LINE4].each { |l| all.should contain(l) }
      all.should contain("200 OK")                                        # the head is part of the pane too
      all.index("LINE1").not_nil!.should be < all.index("LINE4").not_nil! # document order

      # With a selection held, `y` still means the selection.
      view.detail_select_line
      view.detail_selection?.should be_true
      view.detail_copy_text.should_not eq(all)
    end
  end

  it "opens on the strip, flips to the body level, and resets to the strip on re-open" do
    with_store do |store|
      add_flow(store, "GET", "/api", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      view.detail_strip_focus?.should be_true # a fresh open lands on the STRIP
      view.set_detail_focus(:body)            # enters the body (caret/text)
      view.detail_strip_focus?.should be_false
      view.open_detail(store).should be_true # re-opening resets the sub-state to STRIP
      view.detail_strip_focus?.should be_true
    end
  end

  # Was: "follows the caret horizontally as ←/→ walk a long line (no explicit h-scroll)".
  # The caret no longer drags a horizontal offset — the line is wrapped, so walking ←/→ to
  # its end lands the caret on a continuation row that is already drawn. What is still under
  # test is that the walk REACHES the end of the line and the pane keeps showing it.
  it "walks the caret to the end of a wrapped line without scrolling the pane sideways" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/api", http_version: "HTTP/1.1",
        head: "GET /api HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: ("HEAD" + ("." * 100) + "TAIL").to_slice, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      rect = Rect.new(0, 0, 80, 16)
      # The first render publishes the body's content width, which the wrap is keyed on.
      b0 = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(b0), rect)
      b0.contains?("HEAD").should be_true
      b0.contains?("TAIL").should be_true # already on a continuation row

      # Park the caret at the start of the long body line, then walk it to end-of-line
      # (the body has no trailing newline, so moving past EOL clamps — it never wraps).
      row = view.detail_search_lines("HEAD").first
      view.goto_detail_line(row + 1)
      130.times { view.detail_move(0, 1) } # plain ←/→ horizontal caret
      view.detail_read.cy.should eq(row)
      view.detail_read.cx.should eq(108) # HEAD + 100 dots + TAIL

      b1 = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(b1), rect)
      b1.contains?("TAIL").should be_true # the caret's row is still on screen …
      b1.contains?("HEAD").should be_true # … and so is the line's start
    end
  end

  it "pretty-prints a JSON response body when enabled, and restores raw when off" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/api", http_version: "HTTP/1.1",
        head: "GET /api HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice,
        body: %({"a":1,"b":[1,2]}).to_slice, content_type: "application/json"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      view.pretty = true
      backend = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 16))
      backend.contains?(%("a": 1)).should be_true # reflowed (space after colon)
      backend.contains?("PRETTY").should be_true  # indicator

      view.pretty = false # display-only toggle restores the raw, single-line body
      raw = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(raw), Rect.new(0, 0, 80, 16))
      raw.contains?(%("a": 1)).should be_false
      raw.contains?("RAW").should be_true
    end
  end

  it "renders a MessagePack body as JSON instead of the binary placeholder" do
    # Both msgpack and CBOR encode the integer 0 as a NUL byte, so essentially every real body
    # of either trips the NUL sniff — without the exemption the pretty branch below it is dead
    # code for exactly the two formats it was added for.
    with_store do |store|
      # {"a": 0, "b": <2 raw bytes>} — the integer 0 IS a NUL byte in both formats, which is
      # exactly why the placeholder would otherwise swallow the body.
      body = Bytes[0x82, 0xa1, 0x61, 0x00, 0xa1, 0x62, 0xc4, 0x02, 0xff, 0xfe]
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/rpc", http_version: "HTTP/1.1",
        head: "GET /rpc HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/msgpack\r\n\r\n".to_slice,
        body: body, content_type: "application/msgpack"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      # The placeholder is skipped only when a RENDERING exists, so the reflow has to be on —
      # exempting on the content-type alone would dump the raw bytes into the pane with `p` off.
      raw = MemoryBackend.new(90, 20)
      view.render_detail(Screen.new(raw), Rect.new(0, 0, 90, 20))
      raw.contains?("binary body").should be_true

      view.pretty = true
      backend = MemoryBackend.new(90, 20)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 90, 20))
      backend.contains?(%("a": 0)).should be_true # the document, as JSON
      backend.contains?("$bin").should be_true    # what JSON cannot hold, named
      backend.contains?("decoded: msgpack").should be_true
      backend.contains?("binary body").should be_false # NOT the placeholder

      # The bytes are still one keypress away, which is what makes the rendering safe to offer.
      view.toggle_detail_hex
      hex = MemoryBackend.new(90, 20)
      view.render_detail(Screen.new(hex), Rect.new(0, 0, 90, 20))
      hex.contains?("00000000").should be_true
    end
  end

  it "shows a placeholder for a binary response body instead of rendering it as text" do
    with_store do |store|
      # A webp-ish body: RIFF header + a NUL byte (the binary marker) + bytes that,
      # decoded as UTF-8, would be terminal-corrupting garbage.
      binary = Bytes[0x52, 0x49, 0x46, 0x46, 0x00, 0x1b, 0x5b, 0x32, 0x4a, 0xff, 0xfe]
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/img", http_version: "HTTP/1.1",
        head: "GET /img HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: image/webp\r\n\r\n".to_slice,
        body: binary, content_type: "image/webp"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response

      backend = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 16))
      backend.contains?("binary body").should be_true # placeholder shown
      backend.contains?("hex view").should be_true    # points at the hex view
      backend.contains?("RIFF").should be_false       # raw bytes NOT rendered as text

      # The byte-exact hex view is still one keypress away (^X).
      view.toggle_detail_hex
      hex = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(hex), Rect.new(0, 0, 80, 16))
      hex.contains?("00000000").should be_true     # offset column of the hex dump
      hex.contains?("binary body").should be_false # placeholder gone in hex mode

      # Reveal-whitespace (b) must NOT re-render the raw binary as text — it renders
      # bytes as text just like the normal path, so it stays gated to the placeholder.
      view.toggle_detail_hex # back to text
      view.reveal = true
      ws = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(ws), Rect.new(0, 0, 80, 16))
      ws.contains?("binary body").should be_true # placeholder, not raw bytes
      ws.contains?("RIFF").should be_false
    end
  end

  # Reveal maps tabs to a one-column arrow, while the ordinary pane now names a raw tab with
  # a wider badge. Wrapping uses the current representation's width, so each mode remains
  # internally aligned and the response tail stays reachable.
  it "wraps a tab-filled response line onto continuation rows in reveal mode" do
    with_store do |store|
      line = "STARTTOK#{"\t" * 100}ENDTOK"
      Screen.display_width(line).should eq(514) # default display names each tab with a badge
      revealed_width = Reveal.styled(line, false, 600).sum { |span| Screen.draw_width(span.text) }
      revealed_width.should eq(114) # reveal paints one arrow cell per tab
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/t", http_version: "HTTP/1.1",
        head: "GET /t HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n#{line}".to_slice,
        body: line.to_slice, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request → response
      view.reveal = true

      rect = Rect.new(0, 0, 80, 16)
      at0 = MemoryBackend.new(80, 16)
      view.render_detail(Screen.new(at0), rect)
      at0.contains?("STARTTOK").should be_true
      at0.contains?("→").should be_true      # reveal is drawing tab markers
      at0.contains?("ENDTOK").should be_true # …and the tail wrapped into view

      # The two must be on different rows: 114 drawn columns cannot fit one ~76-column row.
      start_y = (0...16).find { |y| at0.row(y).includes?("STARTTOK") }.not_nil!
      end_y = (0...16).find { |y| at0.row(y).includes?("ENDTOK") }.not_nil!
      end_y.should be > start_y
    end
  end

  it "refresh_detail picks up a Pending flow's response but skips a stable Complete one" do
    with_store do |store|
      pid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/p", http_version: "HTTP/1.1",
        head: "GET /p HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true # the (only) Pending flow

      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: pid, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: "done".to_slice, content_type: "text/plain"))
      view.refresh_detail(store).should be_true # Pending → picks up the now-Complete response

      # Now Complete + non-streaming → immutable; further pokes are skipped (no rebuild).
      view.refresh_detail(store).should be_false
    end
  end

  # A busy capture pokes the open detail several times a second. On HTTP/2 only the
  # connection's frame log moves, so the exchange itself is not read and decoded again.
  it "refresh_detail follows a settled h2 flow's frame log without re-reading the flow" do
    with_store do |store|
      conn = store.insert_h2_connection("h.test", 443, "h2")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/2",
        head: "GET / HTTP/2\r\n\r\n".to_slice, body: nil,
        h2_conn_id: conn, h2_stream_id: 1_i64, source: Gori::FlowSource::Kind::Proxy))
      answer = ->(body : String) do
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice, body: body.to_slice))
      end
      frame = -> do
        store.insert_h2_frame(conn, "out", 0x1_u8, 0x5_u8, 1_u32, "hdr".to_slice)
        store.flush
      end
      answer.call("first")
      frame.call
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      held = view.@detail.not_nil!.response_body.not_nil!.to_unsafe

      view.refresh_detail(store).should be_false # nothing moved
      frame.call
      view.refresh_detail(store).should be_true
      view.@detail_frames.not_nil!.size.should eq(2)
      view.@detail_frames_total.should eq(2)
      view.@detail.not_nil!.response_body.not_nil!.to_unsafe.should eq(held) # not read again

      # FRAMES on screen: a new frame shows up in it.
      view.set_detail_pane_public(:frames)
      drawn = -> do
        b = MemoryBackend.new(100, 12)
        view.render_detail(Screen.new(b), Rect.new(0, 0, 100, 12))
        (0...12).count { |y| b.row(y).includes?("Headers") }
      end
      drawn.call.should eq(2)
      frame.call
      view.refresh_detail(store).should be_true
      drawn.call.should eq(3)

      # An update naming the open flow reads it whole, once.
      answer.call("second")
      view.on_event(Gori::Store::FlowEvent.new(id, :updated), store)
      view.refresh_detail(store).should be_true
      String.new(view.@detail.not_nil!.response_body.not_nil!).should eq("second")
      view.refresh_detail(store).should be_false
    end
  end

  it "shows the raw h2 frame log in the detail FRAMES pane" do
    with_store do |store|
      conn = store.insert_h2_connection("h.test", 443, "h2")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/2",
        head: "GET / HTTP/2\r\n\r\n".to_slice, body: nil,
        h2_conn_id: conn, h2_stream_id: 1_i64, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice))
      store.insert_h2_frame(conn, "out", 0x4_u8, 0_u8, 0_u32, Bytes.new(18))    # SETTINGS stream 0
      store.insert_h2_frame(conn, "out", 0x1_u8, 0x5_u8, 1_u32, "hdr".to_slice) # HEADERS stream 1
      store.flush                                                               # h2 frames are fire-and-forget — barrier before the view reads them

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      frames = view.@detail_frames.not_nil!
      frames.map(&.length).should eq([18, 3])
      frames.all?(&.payload.empty?).should be_true
      view.toggle_pane # request -> response
      view.toggle_pane # response -> frames (h2)

      backend = MemoryBackend.new(100, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("FRAMES (h2)").should be_true
      backend.contains?("Settings").should be_true
      backend.contains?("Headers").should be_true
      backend.contains?("stream=1").should be_true
    end
  end

  # #825: the same pane for an intercepted HTTP/3 flow. The type numbers are a different
  # vocabulary there (3 is CANCEL_PUSH, not RST_STREAM) and a frame has no flags to print.
  it "names the pane FRAMES (h3) and reads HTTP/3 frame types for an HTTP/3 flow" do
    with_store do |store|
      conn = store.insert_h2_connection("h.test", 443, "h3")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/3",
        head: "GET / HTTP/3\r\n\r\n".to_slice, body: nil,
        h2_conn_id: conn, h2_stream_id: 0_i64, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/3 200\r\n\r\n".to_slice))
      store.insert_h3_frame(conn, "out", 0x4_u64, 2_i64, Bytes.new(3))      # SETTINGS, control stream
      store.insert_h3_frame(conn, "out", 0x1_u64, 0_i64, "hdr".to_slice)    # HEADERS
      store.insert_h3_frame(conn, "in", 0x3_u64, 3_i64, Bytes[0x00])        # CANCEL_PUSH
      store.insert_h3_frame(conn, "in", 0x21_u64, 0_i64, "grease".to_slice) # a reserved type
      store.flush

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.@detail_frames.not_nil!.map(&.length).should eq([3, 3, 1, 6])
      view.toggle_pane
      view.toggle_pane

      backend = MemoryBackend.new(100, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("FRAMES (h3)").should be_true
      backend.contains?("FRAMES (h2)").should be_false
      backend.contains?("SETTINGS").should be_true
      backend.contains?("HEADERS").should be_true
      backend.contains?("CANCEL_PUSH").should be_true
      backend.contains?("GREASE(0x21)").should be_true
      backend.contains?("stream=0").should be_true
      backend.contains?("flags=").should be_false
    end
  end

  # The column is a bare INTEGER, so an imported or foreign database can hold a type outside
  # 0..255; the checked `to_u8` raised on render instead of naming it.
  it "names an out-of-range h2 frame type from a foreign database instead of raising" do
    with_store do |store|
      conn = store.insert_h2_connection("h.test", 443, "h2")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/2",
        head: "GET / HTTP/2\r\n\r\n".to_slice, body: nil,
        h2_conn_id: conn, h2_stream_id: 1_i64, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice))
      store.insert_h2_frame(conn, "out", 0x1_u8, 0x5_u8, 1_u32, "hdr".to_slice)
      store.flush
      store.@db.exec("UPDATE h2_frames SET type = 300")

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane
      view.toggle_pane
      backend = MemoryBackend.new(100, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("TYPE300").should be_true
    end
  end

  it "walks detail panes REQ→RES→FRAMES with ←/→, stopping at the ends" do
    with_store do |store|
      conn = store.insert_h2_connection("h.test", 443, "h2")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/2",
        head: "GET / HTTP/2\r\n\r\n".to_slice, body: nil,
        h2_conn_id: conn, h2_stream_id: 1_i64, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice))
      store.insert_h2_frame(conn, "out", 0x1_u8, 0x5_u8, 1_u32, "hdr".to_slice)
      store.flush

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true # starts on REQUEST

      view.detail_pane_advance(-1).should be_false # ← at REQUEST steps off (Runner closes)
      view.detail_pane_advance(1).should be_true   # REQ → RES
      view.detail_pane_advance(1).should be_true   # RES → FRAMES
      view.detail_pane_advance(1).should be_false  # → at FRAMES steps off (no-op)

      backend = MemoryBackend.new(100, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("FRAMES (h2)").should be_true # right walked all the way to FRAMES

      view.detail_pane_advance(-1).should be_true  # FRAMES → RES
      view.detail_pane_advance(-1).should be_true  # RES → REQ
      view.detail_pane_advance(-1).should be_false # ← past REQUEST steps off again
    end
  end

  it "has only REQ↔RES panes when there are no h2 frames" do
    with_store do |store|
      add_flow(store, "GET", "/x", status: 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true      # REQUEST
      view.detail_pane_advance(1).should be_true  # REQ → RES
      view.detail_pane_advance(1).should be_false # no FRAMES pane → stop at RES
      view.detail_pane_advance(-1).should be_true # RES → REQ
    end
  end

  it "shows ALL pane chips in the detail header (not just the active one)" do
    with_store do |store|
      add_flow(store, "GET", "/x", status: 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true # active = REQUEST

      backend = MemoryBackend.new(100, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("REQUEST").should be_true  # active chip
      backend.contains?("RESPONSE").should be_true # inactive chip still shown — "there's more behind"
    end
  end

  it "renders a gRPC response body as framed messages" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "grpc.test", port: 443,
        method: "POST", target: "/svc/Method", http_version: "HTTP/2",
        head: "POST /svc/Method HTTP/2\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      # one gRPC message "hi": flag 0 + len 2 + "hi"
      gbody = IO::Memory.new
      gbody.write(Bytes[0x00, 0x00, 0x00, 0x00, 0x02])
      gbody << "hi"
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/2 200\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: gbody.to_slice))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response (gRPC body)

      backend = MemoryBackend.new(100, 14)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 14))
      backend.contains?("message #1").should be_true
      backend.contains?("2b").should be_true
    end
  end

  # `Grpc.scan`'s residual is the finding in a gRPC parser test — a length prefix claiming
  # more than arrived is one of the standard probes. This pane called `Grpc.messages`, which
  # throws the residual away, so it rendered as "(no complete gRPC messages)" with no byte
  # count: indistinguishable from a body that simply is not gRPC, while `gori run show
  # --format json` reported the whole thing.
  it "reports gRPC bytes that are not a complete frame instead of showing nothing" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "grpc.test", port: 443,
        method: "POST", target: "/svc/Method", http_version: "HTTP/2",
        head: "POST /svc/Method HTTP/2\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      # a length prefix claiming 9999 bytes with 5 arriving: 10 unframeable tail bytes
      gbody = IO::Memory.new
      gbody.write(Bytes[0x00, 0x00, 0x00, 0x27, 0x0f])
      gbody << "short"
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/2 200\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: gbody.to_slice))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response (gRPC body)

      backend = MemoryBackend.new(120, 14)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 14))
      backend.contains?("10 bytes are not a complete gRPC frame").should be_true
      backend.contains?("no complete gRPC messages").should be_false
    end
  end

  it "opens detail and renders the raw request bytes" do
    with_store do |store|
      add_flow(store, "GET", "/secret", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("REQUEST").should be_true
      backend.contains?("GET /secret HTTP/1.1").should be_true
    end
  end

  it "renders truncation banner with N of M bytes and settings hint when request or response body is capped" do
    with_store do |store|
      req_body = "captured-req-body".to_slice
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "POST", target: "/upload", http_version: "HTTP/1.1",
        head: "POST /upload HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
        body: req_body,
        body_truncated: true,
        body_size: 50_000_i64, source: Gori::FlowSource::Kind::Proxy))

      resp_body = "captured-resp-body".to_slice
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: resp_body,
        body_truncated: true,
        body_size: 150_000_i64))

      # One pane at a time: the banner sentence is under test, not a half-width wrap of it.
      prev_split = Gori::Settings.history_split_detail?
      Gori::Settings.history_split_detail = false
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      # Request pane
      backend_req = MemoryBackend.new(140, 20)
      view.render_detail(Screen.new(backend_req), Rect.new(0, 0, 140, 20))
      backend_req.contains?("body truncated at capture cap, 17 of 50000 bytes").should be_true
      backend_req.contains?("Settings → Network / capture_max_mib").should be_true

      # Response pane
      view.toggle_pane
      backend_resp = MemoryBackend.new(140, 20)
      view.render_detail(Screen.new(backend_resp), Rect.new(0, 0, 140, 20))
      backend_resp.contains?("body truncated at capture cap, 18 of 150000 bytes").should be_true
      backend_resp.contains?("Settings → Network / capture_max_mib").should be_true
    ensure
      Gori::Settings.history_split_detail = prev_split.not_nil!
    end
  end

  it "does not render truncation banner for intact bodies" do
    with_store do |store|
      add_flow(store, "POST", "/intact", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(140, 20)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 140, 20))
      backend.contains?("body truncated at capture cap").should be_false

      view.toggle_pane
      backend_resp = MemoryBackend.new(140, 20)
      view.render_detail(Screen.new(backend_resp), Rect.new(0, 0, 140, 20))
      backend_resp.contains?("body truncated at capture cap").should be_false
    end
  end

  it "bounds the in-memory window during long live capture (drops oldest, keeps newest)" do
    with_store do |store|
      view = HistoryView.new(max_rows: 10, trim_slack: 4)
      view.reload(store)
      last_id = 0_i64
      # append well past the window via live :inserted events
      20.times do
        last_id = add_flow(store, "GET", "/x", 200)
        view.on_event(Gori::Store::FlowEvent.new(last_id, :inserted), store)
      end
      view.rows.size.should be <= 10 + 4 # never grows without bound
      view.follow?.should be_true
      view.selected_id.should eq(last_id) # following stays pinned to the newest flow
      # the oldest rows have left the window; the newest sits at the top (newest-first)
      view.rows.first.id.should eq(last_id)
    end
  end

  it "keeps one page on the live tail, and more for a cursor parked below it" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      insert = -> { view.on_event(Gori::Store::FlowEvent.new(add_flow(store, "GET", "/x", 200), :inserted), store) }
      (HistoryView::PAGE + HistoryView::TRIM_SLACK + 1).times { insert.call }
      view.rows.size.should eq(HistoryView::PAGE)
      view.move(HistoryView::PAGE - 1)
      parked = view.selected_id
      (HistoryView::TRIM_SLACK + 1).times { insert.call }
      view.selected_id.should eq(parked)
      view.rows.size.should be > HistoryView::PAGE + HistoryView::TRIM_SLACK
    end
  end

  it "reload is page-capped and list rows never carry body BLOBs" do
    with_store do |store|
      1_200.times { |i| add_flow(store, "GET", "/p/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.rows.size.should eq(HistoryView::PAGE)
      view.rows.each do |r|
        r.responds_to?(:request_body).should be_false
        r.responds_to?(:response_body).should be_false
      end
    end
  end

  it "opens a large multi-line response detail and paints a scroll window without hang" do
    with_store do |store|
      # ~0.75 MiB of short lines — representative near-cap text body for open+scroll.
      line = ("y" * 30) + "\n"
      n = 25_000
      io = IO::Memory.new(line.bytesize * n)
      n.times { io << line }
      body = io.to_slice
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/big", http_version: "HTTP/1.1",
        head: "GET /big HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: body, content_type: "text/plain"))

      view = HistoryView.new
      view.reload(store)
      t0 = Time.instant
      view.open_detail(store).should be_true
      open_ms = (Time.instant - t0).total_milliseconds
      open_ms.should be < 3_000.0

      backend = MemoryBackend.new(100, 30)
      t1 = Time.instant
      5.times do |frame|
        view.scroll_detail(20) if frame > 0
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 30), focused: true)
      end
      paint_ms = (Time.instant - t1).total_milliseconds
      paint_ms.should be < 3_000.0
      (backend.contains?("RESPONSE") || backend.contains?("REQUEST")).should be_true

      # Caret steps must not rematerialise every BodyLines string (was detail_plain_lines).
      t2 = Time.instant
      200.times { view.detail_move(1, 0) }
      move_ms = (Time.instant - t2).total_milliseconds
      move_ms.should be < 500.0
    end
  end

  it "preview refresh uses capped body load (not full multi-MiB BLOB)" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        big = Bytes.new(300_000) { 65_u8 }
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/preview-big", http_version: "HTTP/1.1",
          head: "GET /preview-big HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: big, content_type: "text/plain"))
        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        # Render must not raise; preview path only needs a prefix of the body.
        backend = MemoryBackend.new(100, 30)
        view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 30))
        backend.contains?("REQUEST").should be_true
        backend.contains?("RESPONSE").should be_true
        # Cap invariant: store API used by preview is body_max-aware
        cap = Gori::Settings.preview_body_cap
        d = store.get_flow(id, body_max: cap + 1).not_nil!
        d.response_body.not_nil!.size.should eq(cap + 1)
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "syntax-highlights the request line and headers in the detail view" do
    with_store do |store|
      add_flow(store, "GET", "/secret", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 12), focused: false)
      # the request line: GET coloured by verb, host header name accented
      ry = (0...12).find { |y| backend.row(y).includes?("GET /secret HTTP") }.not_nil!
      gx = backend.row(ry).index("GET /secret HTTP").not_nil!
      backend.fg_at(gx, ry).should eq(Theme.method_color("GET")) # GET → green
      hy = (0...12).find { |y| backend.row(y).includes?("Host") }.not_nil!
      hx = backend.row(hy).index("Host").not_nil!
      backend.fg_at(hx, hy).should eq(Theme.syn_header)
    end
  end

  it "offers Unicode decoding for the response and keeps raw JSON escapes until toggled" do
    with_store do |store|
      id = add_flow(store, "GET", "/unicode", 200)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice,
        body: "{\"x\":\"\\u003c\\u200b\"}".to_slice))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # REQUEST → RESPONSE

      raw = MemoryBackend.new(100, 20)
      view.render_detail(Screen.new(raw), Rect.new(0, 0, 100, 20), focused: false)
      raw.contains?("\\u003c\\u200b").should be_true

      view.toggle_unicode_decoding
      decoded = MemoryBackend.new(100, 20)
      view.render_detail(Screen.new(decoded), Rect.new(0, 0, 100, 20), focused: false)
      decoded.contains?("<⟨ZWSP⟩").should be_true
      decoded.contains?("2 escapes").should be_true
    end
  end

  # The card and footer follow "nothing here and nothing typed"; the space menu follows "the
  # project holds no flow", which a query in the bar does not change.
  it "tells an empty project from the first-run card" do
    with_store do |store|
      view = HistoryView.new
      view.project_empty?.should be_false # not loaded yet: claim nothing
      view.reload(store)
      view.project_empty?.should be_true
      view.awaiting_first_flow?.should be_true
      view.set_query("zzz")
      view.reload(store)
      view.project_empty?.should be_true
      view.awaiting_first_flow?.should be_false
    end
  end

  it "renders an empty-state when no flows are captured" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      backend = MemoryBackend.new(80, 14)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 14),
        listen: {"127.0.0.1", 8070}, capturing: true)
      backend.contains?("waiting for traffic").should be_true
      backend.contains?("localhost:8070").should be_true
      backend.contains?("Open browser").should be_true
      backend.contains?("FLOW LOG").should be_true
    end
  end

  it "does not fall back to the 101 handshake bytes for hex/reveal on the WS MESSAGES pane" do
    with_store do |store|
      id = add_flow(store, "GET", "/ws", 101) # response head = the 101 handshake
      store.insert_ws_message(id, "out", 1, "hello".to_slice)
      store.insert_ws_message(id, "in", 1, "world".to_slice)

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      2.times { view.toggle_pane } # REQUEST -> RESPONSE (the handshake) -> MESSAGES

      # x (hex) must be a no-op on a synthetic transcript — never a hex dump of the
      # bare "HTTP/1.1 101" handshake (whose bytes hold neither "hello" nor "world").
      view.toggle_detail_hex
      hexb = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(hexb), Rect.new(0, 0, 80, 12))
      hexb.contains?("hello").should be_true
      hexb.contains?("world").should be_true

      # w (reveal) likewise stays on the message log, not the handshake.
      view.toggle_detail_hex # back to text
      view.reveal = true
      wsb = MemoryBackend.new(80, 12)
      view.render_detail(Screen.new(wsb), Rect.new(0, 0, 80, 12))
      wsb.contains?("hello").should be_true
      wsb.contains?("world").should be_true
    end
  end

  it "gates reveal-whitespace on a gRPC body (keeps the framed view, avoids raw-protobuf desync)" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "grpc.test", port: 443,
        method: "POST", target: "/svc/Method", http_version: "HTTP/2",
        head: "POST /svc/Method HTTP/2\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      gbody = IO::Memory.new
      gbody.write(Bytes[0x00, 0x00, 0x00, 0x00, 0x02]) # flag 0 + len 2
      gbody << "hi"
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/2 200\r\ncontent-type: application/grpc\r\n\r\n".to_slice, body: gbody.to_slice))

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response (gRPC body)

      view.reveal = true # 'w' — must NOT swap the framed view for reveal-glyphed protobuf
      backend = MemoryBackend.new(100, 14)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 100, 14))
      backend.contains?("message #1").should be_true # still the framed view
    end
  end

  it "keeps the newest capture visible after a live insert while not following" do
    with_store do |store|
      add_flow(store, "GET", "/A", 200)
      add_flow(store, "GET", "/B", 200)
      view = HistoryView.new
      view.reload(store) # newest-first [B, A], following (top)
      view.select_row(1) # click the older row A → follow off, scroll 0
      view.follow?.should be_false

      cid = add_flow(store, "GET", "/C", 200)
      view.on_event(Gori::Store::FlowEvent.new(cid, :inserted), store) # [C,B,A]; @scroll bumped to 1

      backend = MemoryBackend.new(80, 30) # ample room for all 3 rows
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 30))
      body = (0...30).map { |y| backend.row(y) }.join("\n")
      body.should contain("/C") # newest row must not be stranded above the top
      body.should contain("/A")
    end
  end

  it "counts flows that arrive while not following on the follow chip" do
    with_store do |store|
      add_flow(store, "GET", "/A", 200)
      add_flow(store, "GET", "/B", 200)
      view = HistoryView.new
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.select_row(1) # off the newest row → follow off
      2.times do |i|
        id = add_flow(store, "GET", "/new#{i}", 200)
        view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
      end
      view.unseen_count.should eq(2)
      backend = MemoryBackend.new(100, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.row(0).should contain("follow:off +2")

      view.toggle_follow # back on the live tail: the count is spent
      after = MemoryBackend.new(100, 12)
      view.render_list(Screen.new(after), Rect.new(0, 0, 100, 12))
      view.unseen_count.should eq(0)
      after.row(0).should_not contain("+2")
    end
  end

  it "back_to_live selects the newest flow and turns follow on, in either order" do
    [nil, "oldest"].each do |order|
      prev = Gori::Settings.history_list_order
      begin
        Gori::Settings.history_list_order = order if order
        with_store do |store|
          add_flow(store, "GET", "/A", 200)
          newest = add_flow(store, "GET", "/B", 200)
          view = HistoryView.new
          view.reload(store)
          # The newest row is row 0 newest-first and the last row oldest-first, so the
          # other row is 1 in the default order and 0 in "oldest".
          view.select_row(order ? 0 : 1)
          view.follow?.should be_false
          view.selected_id.should_not eq(newest)

          view.back_to_live
          view.selected_id.should eq(newest)
          view.follow?.should be_true

          view.back_to_live
          view.selected_id.should eq(newest)
          view.follow?.should be_true
        end
      ensure
        Gori::Settings.history_list_order = prev
      end
    end
  end

  it "back_to_live on an empty list turns follow on and does not raise" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      view.toggle_follow # the state Clear history leaves behind
      view.follow?.should be_false
      view.back_to_live
      view.follow?.should be_true
      view.selected.should eq(0)
    end
  end

  # A focused preview pane holds a following cursor on its flow, so it must hand focus back
  # to the list or the next capture would leave the cursor behind while the chip says follow.
  it "back_to_live hands a focused preview pane back so follow keeps following" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        add_flow(store, "GET", "/A", 200)
        view = HistoryView.new
        view.reload(store)
        view.set_preview_focus(:req)
        view.back_to_live
        view.preview_focus.should eq(:list)

        newest = add_flow(store, "GET", "/B", 200)
        view.on_event(Gori::Store::FlowEvent.new(newest, :inserted), store)
        view.selected_id.should eq(newest)
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  # `t` leaves the anchor on the marked row. The jump is a plain move, so the next
  # ⇧arrow starts at the newest row instead of sweeping back to that anchor.
  it "back_to_live re-seeds the mark anchor and keeps a t mark" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(2)
      view.toggle_mark
      view.marked?(ids[1]).should be_true

      view.back_to_live
      view.selected_id.should eq(ids[3])
      view.follow?.should be_true
      view.extend_marks(1)
      view.marked_ids.should eq([ids[3], ids[2], ids[1]])
    end
  end

  # An empty list gave the baseline nothing to take, so the first arrival was itself
  # taken as seen: two new flows read `+1`.
  it "counts the first flow that arrives after follow goes off on an empty list" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.toggle_follow
      2.times do |i|
        id = add_flow(store, "GET", "/new#{i}", 200)
        view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
        view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      end
      view.unseen_count.should eq(2)
    end
  end

  # The same empty-list baseline on the reload road: a peer (`gori mcp`, `gori run`) writes
  # flows with no in-process FlowEvent, and three new flows read `+1`.
  it "counts a peer's flows that land by reload after follow goes off on an empty list" do
    with_store do |store|
      view = HistoryView.new
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.toggle_follow
      2.times { |i| add_flow(store, "GET", "/peer#{i}", 200) }
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      add_flow(store, "GET", "/peer2", 200)
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.unseen_count.should eq(3)
    end
  end

  # Following sees the whole store, not just the rows the query shows: a filter that matched
  # nothing must not leave the existing flows to read `+N` once it is cleared.
  it "counts none of the old flows a cleared filter reveals" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/old#{i}", 200) }
      view = HistoryView.new
      view.set_query("status:500")
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.rows.should be_empty
      view.toggle_follow
      view.set_query("")
      view.reload(store)
      view.rows.size.should eq(3)
      view.unseen_count.should eq(0)
    end
  end

  it "counts only the new flows a filter keeps" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.render_list(Screen.new(MemoryBackend.new(100, 12)), Rect.new(0, 0, 100, 12))
      view.toggle_follow
      view.set_query("status:500")
      view.reload(store)
      add_flow(store, "GET", "/ok", 200)
      add_flow(store, "GET", "/boom", 500)
      view.reload(store)
      view.unseen_count.should eq(1)
    end
  end

  it "keeps a requested dropdown across asynchronous host completions" do
    view = HistoryView.new
    requested = [] of String
    view.host_suggest_handler = ->(prefix : String) { requested << prefix; nil }
    view.set_query("host:a")
    view.start_query
    view.popup_down
    view.popup_open?.should be_false
    requested.should eq(["a"])
    view.apply_host_suggestions("a", ["api.test"])
    view.popup_open?.should be_true

    view.query_insert('p')
    view.popup_open?.should be_false
    requested.should eq(["a", "ap"])
    view.apply_host_suggestions("ap", ["api.test"])
    view.popup_open?.should be_true

    view.query_insert('i')
    view.popup_close
    view.apply_host_suggestions("api", ["api.test"])
    view.popup_open?.should be_false
  end

  it "does not reopen a loading dropdown after leaving the host token or query bar" do
    view = HistoryView.new
    view.host_suggest_handler = ->(_prefix : String) { nil }
    view.set_query("host:a")
    view.start_query
    view.popup_down
    view.query_insert(' ')
    view.apply_host_suggestions("a", ["api.test"])
    view.query_insert('m')
    view.popup_open?.should be_false

    view.set_query("host:b")
    view.popup_down
    view.stop_query
    view.apply_host_suggestions("b", ["beta.test"])
    view.popup_open?.should be_false
  end

  # ↵ with the dropdown open must be able to TERMINATE. Re-deriving candidates after a splice can
  # hand back the token that was just completed — `method:GET` narrows the value pool to exactly
  # `["method:GET"]` — so a popup that re-opens itself would make every ↵ re-splice the identical
  # string and `stop_query` unreachable: the bar could not be left with Enter at all.
  it "closes the dropdown when Enter completes, so the filter bar can still be exited" do
    view = HistoryView.new
    view.start_query
    "met".each_char { |c| view.query_insert(c) }
    view.popup_down # open it
    view.popup_open?.should be_true

    view.query_complete(close: true).should be_true
    view.query.should eq("method:")
    view.popup_open?.should be_false # ...so the NEXT ↵ reaches stop_query

    # Tab is the chaining gesture and deliberately keeps it open: field → value in two presses.
    view.popup_down
    view.query_complete.should be_true
    view.query.should eq("method:GET")
    view.popup_open?.should be_true
  end

  it "Tab-completes an operator without eating the token's opening paren" do
    # Candidates are spliced over the token's whole span, so a bare `OR` over `(O` would delete
    # the paren and dissolve the group being typed.
    view = HistoryView.new
    view.start_query
    "host:a (O".each_char { |c| view.query_insert(c) }
    view.query_complete.should be_true
    view.query.should eq("host:a (OR")
  end

  it "Tab-completes method/scheme/status statically and host from the store" do
    with_store do |store|
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.example.com", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "https", host: "app.example.com", port: 443,
        method: "POST", target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: app.example.com\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))

      view = HistoryView.new
      view.reload(store)
      view.start_query

      "me".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["method:"])
      view.query_complete.should be_true
      view.query.should eq("method:")

      view.cancel_query
      view.start_query
      "method:P".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["method:POST", "method:PUT", "method:PATCH"])
      view.query_complete.should be_true
      view.query.should eq("method:POST")

      view.cancel_query
      view.start_query
      "scheme:h".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["scheme:http", "scheme:https"])

      view.cancel_query
      view.start_query
      "status:4".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should contain("status:4xx")
      view.query_suggestions.should contain("status:401")

      view.cancel_query
      view.start_query
      "host:ap".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["host:api.example.com", "host:app.example.com"])
      view.query_complete.should be_true
      view.query.should eq("host:api.example.com")

      # Negation prefix is preserved.
      view.cancel_query
      view.start_query
      "-host:app".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["-host:app.example.com"])
    end
  end

  it "rejects an all-invalid QL query instead of matching every flow" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.rows.size.should eq(3)

      view.start_query
      "dur:>2sec".each_char { |c| view.query_insert(c) } # every term invalid → compiles to match-all EMPTY
      view.reload(store)
      view.rows.empty?.should be_true # must NOT show all flows behind an "active" filter

      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      rows = (0...12).map { |y| backend.row(y) }.join("\n")
      rows.should contain("invalid filter")
    end
  end

  it "reports which term is wrong and why in empty-state note for invalid QL" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.start_query
      "status:>=abc AND (".each_char { |c| view.query_insert(c) }
      view.reload(store)
      view.rows.empty?.should be_true

      backend = MemoryBackend.new(100, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 100, 12))
      rows = (0...12).map { |y| backend.row(y) }.join("\n")
      rows.should contain("status:>=abc")
      rows.should contain("status expects a number or class")
    end
  end

  it "flags an invalid regex filter term in the empty-state (not a bare no-match)" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.start_query
      "body~[bad".each_char { |c| view.query_insert(c) } # unterminated class → never-match "0"
      view.reload(store)
      view.rows.empty?.should be_true

      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      rows = (0...12).map { |y| backend.row(y) }.join("\n")
      rows.should contain("invalid regex")
    end
  end

  it "shows the scope-lens empty hint (not the filter hint) when querying with a blank query" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200) # captured on host h.test
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "other.test") # excludes the h.test flow → in-scope set empty
      scope.enable
      view = HistoryView.new
      view.set_scope(scope)
      view.reload(store)
      view.rows.empty?.should be_true
      view.start_query # filter bar open, query still blank

      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      rows = (0...12).map { |y| backend.row(y) }.join("\n")
      rows.should contain("no flows in scope")
      rows.should contain("s clears the scope lens")
      rows.should_not contain("esc clears the filter") # would be misleading — esc won't unfilter
    end
  end

  it "delete_by_id removes one flow and reloads the list" do
    with_store do |store|
      keep = add_flow(store, "GET", "/keep", 200)
      gone = add_flow(store, "GET", "/gone", 200)
      view = HistoryView.new
      view.reload(store)
      view.rows.size.should eq(2)
      view.flow_summary(gone).should contain("GET")
      view.flow_summary(gone).should contain("/gone")

      view.delete_by_id(store, gone)
      view.rows.map(&.id).should eq([keep])
      store.get_flow(gone).should be_nil
    end
  end

  it "clear wipes every flow and empties the list" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      add_flow(store, "POST", "/b", 201)
      view = HistoryView.new
      view.reload(store)
      view.rows.size.should eq(2)

      view.clear(store)
      view.empty?.should be_true
      store.count.should eq(0)
    end
  end
end

# Multi-select marks (#442) — the state the space menu's batch verbs read through
# ExecContext#selected_flow_ids. The whole point of keying on FLOW ID rather than row index is
# that the list reloads, re-sorts and re-filters under the user constantly, so most of these
# assert that a mark survives exactly that.
describe "Gori::Tui::HistoryView marks" do
  it "says when the applied filter filled its page" do
    with_store do |store|
      1001.times { |i| add_flow(store, "GET", "/#{i}", 200, nil, "bulk.test") }
      view = HistoryView.new
      "host:bulk.test".each_char { |c| view.query_insert(c) }
      view.reload(store)
      view.row_count.should eq(1000)
      view.capped?.should be_true

      view.set_query("host:none.test")
      view.reload(store)
      view.capped?.should be_false
    end
  end

  it "starts with no marks, so verbs target the cursor row" do
    with_store do |store|
      id = add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.mark_count.should eq(0)
      view.marked?(id).should be_false
      view.target_ids.should eq([id]) # cursor fallback
    end
  end

  it "toggles the cursor row's mark and advances, so a run of `t` marks consecutive rows" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store) # newest-first: the cursor starts on the newest row
      view.toggle_mark
      view.toggle_mark
      view.mark_count.should eq(2)
      view.marked_ids.should eq([ids[2], ids[1]]) # display order — newest first
      view.target_ids.should eq([ids[2], ids[1]]) # …and that IS the target set now
      # Toggling a marked row again clears it.
      view.select_row(0)
      view.toggle_mark
      view.marked?(ids[2]).should be_false
    end
  end

  # `t` steps toward OLDER, not "down the screen". Under oldest-first the follow cursor parks on
  # the BOTTOM row (newest), where stepping down is a clamp — so a hardcoded +1 made the second
  # `t` land on the same row and un-mark what the first just marked, i.e. a run of `t` marked
  # nothing. Every other mark spec runs the default order, so this is the only cover for it.
  it "marks consecutive rows under oldest-first order too" do
    prev = Gori::Settings.history_list_order
    begin
      Gori::Settings.history_list_order = "oldest"
      with_store do |store|
        ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
        view = HistoryView.new
        view.reload(store)
        view.selected_id.should eq(ids[2]) # follow → newest, which is the BOTTOM row here
        view.toggle_mark
        view.toggle_mark
        view.mark_count.should eq(2)
        view.marked?(ids[2]).should be_true
        view.marked?(ids[1]).should be_true
      end
    ensure
      Gori::Settings.history_list_order = prev
    end
  end

  # The privileged single target must not follow a DISPLAY preference: it decides which flow
  # names an issue, donates Discover's cookies, and seeds the Miner's checkboxes.
  it "picks the same primary target under either list order" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      %w[newest oldest].each do |order|
        prev = Gori::Settings.history_list_order
        begin
          Gori::Settings.history_list_order = order
          view = HistoryView.new
          view.reload(store)
          row_of = ->(id : Int64) { view.rows.index { |r| r.id == id }.not_nil! }
          # Mark the two OLDER flows, then park the cursor on the newest (unmarked) one.
          [ids[0], ids[1]].each do |id|
            view.select_row(row_of.call(id))
            view.toggle_mark
          end
          view.select_row(row_of.call(ids[2]))
          view.marked?(ids[2]).should be_false
          view.primary_target_id.should eq(ids[0]) # the oldest mark, in BOTH orders

          # And the cursor wins outright once it is itself a target.
          view.toggle_mark
          view.select_row(row_of.call(ids[2]))
          view.primary_target_id.should eq(ids[2])
        ensure
          Gori::Settings.history_list_order = prev
        end
      end
    end
  end

  it "saturates the cursor at the last row instead of wrapping" do
    with_store do |store|
      ids = (0...2).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      # Only 2 rows, so the 3rd `t` lands back on the bottom row and un-marks it.
      3.times { view.toggle_mark }
      view.selected_id.should eq(ids[0])
      view.mark_count.should eq(1)
      view.marked?(ids[1]).should be_true
    end
  end

  it "keeps a mark across a reload, a re-sort and a filter change" do
    with_store do |store|
      keep = add_flow(store, "GET", "/keep", 200)
      add_flow(store, "GET", "/other", 500)
      view = HistoryView.new
      view.reload(store)
      view.select_row(view.rows.index { |r| r.id == keep }.not_nil!)
      view.toggle_mark
      view.marked?(keep).should be_true

      view.reload(store)
      view.marked?(keep).should be_true

      # Re-sort: oldest-first flips the row order, and an INDEX-keyed mark would retarget here.
      prev = Gori::Settings.history_list_order
      begin
        Gori::Settings.history_list_order = "oldest"
        view.reload(store)
        view.marked?(keep).should be_true
      ensure
        Gori::Settings.history_list_order = prev
      end

      # Filter the marked flow OUT: the mark set is independent of the visible window, so it
      # survives and is REPORTED as hidden rather than silently lost.
      "status:500".each_char { |c| view.query_insert(c) }
      view.reload(store)
      view.rows.map(&.id).should_not contain(keep)
      view.marked?(keep).should be_true
      view.mark_count.should eq(1)
      view.marked_hidden_count.should eq(1)
    end
  end

  it "marks every row the CURRENT filter shows, unioned with what is already marked" do
    with_store do |store|
      ok = add_flow(store, "GET", "/ok", 200)
      err1 = add_flow(store, "GET", "/e1", 500)
      err2 = add_flow(store, "GET", "/e2", 500)
      view = HistoryView.new
      view.reload(store)
      view.select_row(view.rows.index { |r| r.id == ok }.not_nil!)
      view.toggle_mark # one mark that the filter below excludes

      "status:500".each_char { |c| view.query_insert(c) }
      view.reload(store)
      view.mark_all
      view.mark_count.should eq(3) # the 2 errors PLUS the pre-existing /ok mark
      [ok, err1, err2].each { |id| view.marked?(id).should be_true }
      view.marked_hidden_count.should eq(1) # /ok is marked but filtered out
    end
  end

  it "extends a contiguous range from the anchor, re-seeding it after a plain move" do
    with_store do |store|
      ids = (0...5).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0) # newest row
      view.extend_marks(1)
      view.extend_marks(1)
      view.marked_ids.should eq([ids[4], ids[3], ids[2]]) # anchor + two steps, inclusive

      # A plain move clears the anchor, so the next shift-arrow starts from the NEW cursor
      # instead of silently sweeping everything back to the old one.
      view.clear_marks
      view.select_row(0)
      view.move(1)
      view.move(1) # plain moves → cursor two rows down, anchor cleared
      view.extend_marks(1)
      view.marked_ids.should eq([ids[2], ids[1]])
    end
  end

  # A GUI shift+click SHRINKS the selection when you come back; a plain union would only ever
  # grow, leaving a row marked that the gesture no longer covers and no way to un-mark a range.
  it "gives back what the range gesture added when the range shrinks" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0)
      view.extend_marks(1)
      view.extend_marks(1)
      view.marked_ids.should eq([ids[3], ids[2], ids[1]]) # rows 0..2
      view.extend_marks(-1)
      view.marked_ids.should eq([ids[3], ids[2]]) # row 2 handed back
    end
  end

  it "never hands back a mark the range gesture did not make" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(2)
      view.toggle_mark # an independent mark, made by `t`
      view.select_row(0)
      view.extend_marks(1)
      view.extend_marks(1)  # the range sweeps OVER the `t` mark at row 2
      view.extend_marks(-1) # …and back off it
      # Rows 0..1 from the range, plus row 2 which was never the gesture's to remove.
      view.marked_ids.should eq([ids[3], ids[2], ids[1]])
    end
  end

  # Releasing ⇧ mid-selection and pressing a plain arrow collapses the highlight in every GUI
  # list. Leaving the range marked behind the cursor is the surprising half.
  it "hands the whole range back when a plain cursor move ends the gesture" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0)
      view.extend_marks(1)
      view.extend_marks(1)
      view.mark_count.should eq(3)

      view.end_mark_gesture.should eq(3) # the count is what the toast reports
      view.mark_count.should eq(0)

      # …and the next ⇧arrow opens a fresh range from wherever the cursor now is.
      view.move(-1)
      view.extend_marks(1)
      view.marked_ids.should eq([ids[2], ids[1]])
    end
  end

  # The other half of the split extend_marks already honours: `t`/⇧T marks are deliberate tags,
  # and with no ctrl+arrow to step past them, dropping them here would put a discontiguous set
  # out of reach ("mark this one, skip three, mark that one").
  it "keeps `t` marks when a plain cursor move ends the range gesture" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(2)
      view.toggle_mark # an independent mark, made by `t`
      view.select_row(0)
      view.extend_marks(1)
      view.extend_marks(1) # the range sweeps OVER the `t` mark at row 2
      view.mark_count.should eq(3)

      view.end_mark_gesture.should eq(2) # rows 0..1 only — row 2 was never the gesture's
      view.marked_ids.should eq([ids[1]])
    end
  end

  it "reports nothing handed back when no range gesture is in flight" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(1)
      view.toggle_mark

      # A plain arrow over a `t`-marked list must stay silent (0) rather than toast on
      # every keystroke — and must not touch the mark.
      view.end_mark_gesture.should eq(0)
      view.marked_ids.should eq([ids[1]])
    end
  end

  it "re-seeds the range anchor on a click, like a plain keyboard move" do
    with_store do |store|
      ids = (0...4).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0)
      view.toggle_mark   # anchors on the newest row
      view.select_row(2) # the MOUSE path — must not leave that anchor behind
      view.extend_marks(1)
      # Rows 2..3 only. A stale row-0 anchor would have swept in ids[2] as well.
      view.marked_ids.should eq([ids[3], ids[1], ids[0]])
      view.marked?(ids[2]).should be_false
    end
  end

  it "does not pop focus or scroll a focused preview when extending" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0)
      view.extend_marks(-1) # already at the top: clamps, marks just this row
      view.selected_id.should eq(ids[2])
      view.marked_ids.should eq([ids[2]])

      # With a preview pane focused, `move` scrolls the PREVIEW; extend must still move the
      # list cursor, or shift-down would silently do nothing.
      prev = Gori::Settings.history_preview
      begin
        Gori::Settings.history_preview = true
        view.set_preview_focus(:req)
        view.clear_marks
        view.extend_marks(1)
        view.selected_id.should eq(ids[1])
        view.mark_count.should eq(2)
      ensure
        Gori::Settings.history_preview = prev
      end
    end
  end

  it "prunes the marks it deletes, and drops every mark on a clear" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.mark_all
      view.mark_count.should eq(3)

      # True ⇒ the write COMMITTED. A rollback returns false and leaves the marks alone, since
      # they are the only remaining handle on the set the user asked to delete.
      view.delete_ids(store, [ids[0], ids[1]]).should be_true
      store.count.should eq(1)
      view.mark_count.should eq(1) # deleted ids can't linger and inflate the next count
      view.marked?(ids[2]).should be_true

      view.clear(store)
      view.mark_count.should eq(0)
    end
  end

  it "keeps the marks and the open detail when a clear rolls back" do
    with_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      view.mark_all
      view.open_detail(store).should be_true
      # A closed writer answers every checked write false, the same answer a SQLITE_BUSY
      # rollback gives. `delete_ids` already promised "NOTHING local is touched" on that;
      # `clear` said the same in its toast while it had dropped the marks and closed the
      # drill-in (and reloaded the list from a store it had just been refused by).
      store.close
      view.clear(store).should be_false
      view.mark_count.should eq(3)
      view.detail_flow_id.should eq(ids.last)
    end
  end

  it "renders a marked row distinctly from the cursor row, with a live count" do
    with_store do |store|
      3.times { |i| add_flow(store, "GET", "/p#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("marked").should be_false # nothing marked ⇒ no chip
      backend.contains?("▌").should be_false      # …and no mark gutter

      view.select_row(1)
      view.toggle_mark
      view.toggle_mark
      view.select_row(0) # park the cursor on an UNMARKED row so all three states render
      backend2 = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend2), Rect.new(0, 0, 80, 12))
      backend2.contains?("2 marked").should be_true
      backend2.contains?("▌").should be_true # the fuller mark bar, on the 2 marked rows
      backend2.contains?("▎").should be_true # the cursor bar still reads differently
    end
  end

  it "reports the hidden split on the count chip, so the count never outruns the screen" do
    with_store do |store|
      add_flow(store, "GET", "/ok", 200)
      add_flow(store, "GET", "/err", 500)
      view = HistoryView.new
      view.reload(store)
      view.mark_all
      "status:500".each_char { |c| view.query_insert(c) }
      view.reload(store)
      backend = MemoryBackend.new(80, 12)
      view.render_list(Screen.new(backend), Rect.new(0, 0, 80, 12))
      backend.contains?("2 marked").should be_true
      backend.contains?("1 hidden").should be_true
    end
  end

  # "Copy as…" over the target SET. One flow keeps the familiar single-message format list;
  # N flows get the set-shaped formats, because concatenating N raw dumps is never the ask.
  it "offers single-message formats for one flow and set formats for many" do
    with_store do |store|
      a = add_flow(store, "GET", "/a", 200, host: "one.test")
      b = add_flow(store, "POST", "/b", 200, host: "two.test")
      view = HistoryView.new
      view.reload(store)

      title, opts = view.list_copy_as_menu(store, [a])
      title.should eq("COPY REQUEST AS")
      opts.map(&.key).should contain('u') # URL
      opts.map(&.key).should contain('r') # Raw request

      title, opts = view.list_copy_as_menu(store, [a, b])
      title.should eq("COPY 2 FLOWS AS")
      by_key = opts.to_h { |o| {o.key, o} }
      by_key['u'].label.should eq("URLs")
      by_key['u'].text.lines.size.should eq(2)
      by_key['h'].label.should eq("Host list")
      by_key['h'].text.lines.sort!.should eq(["one.test", "two.test"])
      by_key['l'].label.should eq("cURL")
      # Raw messages contain blank lines, so each is prefixed with a labelled separator
      # rather than joined on a blank line (which would be ambiguous).
      by_key['r'].text.should contain("===== flow ##{a}")
      by_key['r'].text.should contain("===== flow ##{b}")
    end
  end

  # `gori run show --format curl|…` warns on stderr that a capped body is re-sent SHORT; the
  # picker heading is where the TUI says it, before the clipboard.
  it "marks the copy heading when a request body was cut at the capture cap" do
    with_store do |store|
      cut = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "POST", target: "/u", http_version: "HTTP/1.1",
        head: "POST /u HTTP/1.1\r\nHost: h.test\r\nContent-Length: 9\r\n\r\n".to_slice,
        body: "abc".to_slice, body_truncated: true, source: Gori::FlowSource::Kind::Proxy))
      whole = add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.list_copy_as_menu(store, [cut])[0].should eq("COPY REQUEST AS · BODY TRUNCATED")
      view.list_copy_as_menu(store, [cut, whole])[0].should eq("COPY 2 FLOWS AS · BODY TRUNCATED")
      view.list_copy_as_menu(store, [whole])[0].should eq("COPY REQUEST AS")
    end
  end

  # The exchange, which neither raw variant carries alone: request then response, both verbatim.
  it "offers the req+res pair for one flow and per-flow pairs for a set" do
    with_store do |store|
      a = add_flow(store, "GET", "/a", 200, host: "one.test")
      b = add_flow(store, "POST", "/b", 500, host: "two.test")
      view = HistoryView.new
      view.reload(store)

      _, opts = view.list_copy_as_menu(store, [a])
      pair = opts.find { |o| o.key == 'p' }.not_nil!
      pair.label.should eq("Req + Res pair")
      pair.text.should eq("GET /a HTTP/1.1\r\nHost: one.test\r\n\r\n\n\nHTTP/1.1 200 X\r\n\r\nbodybody")

      _, opts = view.list_copy_as_menu(store, [a, b])
      pairs = opts.find { |o| o.key == 'p' }.not_nil!
      pairs.label.should eq("Req + Res pairs")
      pairs.text.should contain("===== flow ##{a}")
      pairs.text.should contain("===== flow ##{b}")
      pairs.text.should contain("HTTP/1.1 500 X") # the response rides along with its request
    end
  end

  # #1912: a conversation for a report, beside the raw bytes.
  it "offers an LLM call's transcript from the list and the detail, and not on another flow" do
    with_store do |store|
      plain = add_flow(store, "GET", "/a", 200)
      llm = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "ai.test", port: 80,
        method: "POST", target: "/v1/chat/completions", http_version: "HTTP/1.1",
        head: "POST /v1/chat/completions HTTP/1.1\r\nHost: ai.test\r\n\r\n".to_slice,
        body: %({"model":"gpt-4o","messages":[{"role":"user","content":"hi"}]}).to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: llm, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice,
        body: %({"choices":[{"index":0,"message":{"content":"hello"},"finish_reason":"stop"}]}).to_slice,
        content_type: "application/json"))
      view = HistoryView.new
      view.reload(store)

      view.list_copy_as_menu(store, [plain])[1].map(&.key).should_not contain('t')
      row = view.list_copy_as_menu(store, [llm])[1].find { |o| o.key == 't' }.not_nil!
      row.label.should eq("LLM transcript")
      row.text.should eq("# LLM call: openai-chat · gpt-4o · stop\n\n## user\n\nhi\n\n## assistant\n\nhello\n")

      view.open_detail(store).should be_true # newest first: the LLM flow
      view.detail_copy_as_menu[1].map(&.key).should contain('t')
    end
  end

  # The drill-in offers the pair from BOTH panes. The pane-local format list says what that
  # pane shows; it is not a rule that the exchange must be reassembled by hand.
  it "offers the req+res pair from both detail panes" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true

      title, opts = view.detail_copy_as_menu
      title.should eq("COPY REQUEST AS")
      pair = opts.find { |o| o.key == 'p' }.not_nil!
      pair.label.should eq("Req + Res pair")
      pair.text.should eq("GET /a HTTP/1.1\r\nHost: h.test\r\n\r\n\n\nHTTP/1.1 200 X\r\n\r\nbodybody")

      view.toggle_pane # request → response
      title, opts = view.detail_copy_as_menu
      title.should eq("COPY RESPONSE AS")
      opts.find { |o| o.key == 'p' }.not_nil!.text.should eq(pair.text) # same exchange, same key
    end
  end

  it "offers no pair for a flow with no response yet" do
    with_store do |store|
      add_flow(store, "GET", "/pending", nil)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      _, opts = view.detail_copy_as_menu
      opts.map(&.key).should contain('r')     # the raw request is still there
      opts.map(&.key).should_not contain('p') # …but there is no exchange to copy
    end
  end

  # A flow still in flight has no response — it contributes its request rather than dropping out.
  it "keeps a response-less flow in the pair set, request only" do
    with_store do |store|
      a = add_flow(store, "GET", "/pending", nil)
      b = add_flow(store, "GET", "/done", 200)
      view = HistoryView.new
      view.reload(store)

      _, opts = view.list_copy_as_menu(store, [a, b])
      pairs = opts.find { |o| o.key == 'p' }.not_nil!
      pairs.text.should contain("GET /pending HTTP/1.1")
      pairs.text.should contain("HTTP/1.1 200 X")

      # …and with no response at all there is no pair to offer for a single flow.
      _, one = view.list_copy_as_menu(store, [a])
      one.map(&.key).should_not contain('p')
      one.map(&.key).should_not contain('s')
    end
  end

  # Past the cap the byte-carrying formats are not offered — AND the bodies are never read.
  # get_flow pulls the full request+response (2 MiB each); ⇧T can hand this a whole page, and
  # this all runs on the single-threaded render loop, so loading N bodies to print N URLs would
  # freeze for the length of the keypress. The counting store below is the regression guard.
  it "drops the byte-carrying copy formats past the cap without loading any body" do
    tmp_counting_store do |store|
      ids = (0..HistoryView::COPY_BYTES_CAP).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      store.reset_counts
      _, opts = view.list_copy_as_menu(store, ids)
      keys = opts.map(&.key)
      keys.should contain('u')
      keys.should contain('h')
      keys.should_not contain('l')      # cURL
      keys.should_not contain('r')      # raw requests
      keys.should_not contain('s')      # raw responses
      keys.should_not contain('p')      # req+res pairs
      store.get_flow_calls.should eq(0) # rows only — no body reads past the cap
      store.flow_row_calls.should eq(ids.size)
    end
  end

  it "loads one body per flow for the byte formats inside the cap" do
    tmp_counting_store do |store|
      ids = (0...3).map { |i| add_flow(store, "GET", "/#{i}", 200) }
      view = HistoryView.new
      view.reload(store)
      store.reset_counts
      _, opts = view.list_copy_as_menu(store, ids)
      opts.map(&.key).should contain('r')
      store.get_flow_calls.should eq(ids.size)
    end
  end

  it "resolves marks through the store, so a mark for a vanished flow is skipped" do
    with_store do |store|
      add_flow(store, "GET", "/a", 200)
      b = add_flow(store, "GET", "/b", 200)
      view = HistoryView.new
      view.reload(store)
      view.mark_all
      store.delete_flow(b) # gone behind the view's back (another surface, a trim)
      _, opts = view.list_copy_as_menu(store, view.target_ids)
      opts.find { |o| o.key == 'u' }.not_nil!.text.lines.size.should eq(1)
    end
  end
end

describe "HistoryView::QL_FIELDS" do
  # Tab-completion must offer exactly what QL implements. `flag:` used to head the list, so
  # `f` + Tab deterministically produced a field with no store behind it (Store#flags_for is
  # a stub): it free-texts, matches nothing, and the empty list reads as "no flows match".
  # `url:` was the reverse — real and working, but never suggested. Pin both directions.
  it "offers no field QL cannot compile, and hides no field it can" do
    fields = Gori::Tui::HistoryView::QL_FIELDS
    fields.should_not contain("flag") # no flow-flag store exists (ql.cr's else branch says so)
    fields.should contain("url")      # a real field that was missing from the suggestions
    fields.should eq(fields.uniq)
  end

  it "suggests a working field for `f`, and never completes to `flag:`" do
    with_store do |store|
      add_flow(store, "GET", "/x", 200)
      view = HistoryView.new
      view.reload(store)
      view.start_query
      "f".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should_not contain("flag:")
      view.query_complete
      view.query.should_not eq("flag:")
    end
  end
end

# A response whose bytes mention IHDR: as text they are a binary placeholder, as raw
# reveal lines they would match.
private def png_flow(store) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
    method: "GET", target: "/logo.png", http_version: "HTTP/1.1",
    head: "GET /logo.png HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  body = Bytes.new(64) { |i| (i * 37 % 256).to_u8 }
  body[0, 8].copy_from(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  body[8, 4].copy_from(Bytes[0, 0, 0, 13]) # the IHDR length — and the NUL the binary sniff keys on
  "IHDR".to_slice.copy_to(body + 12)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n".to_slice,
    body: body, content_type: "image/png"))
  id
end

describe "HistoryView — reveal, paging and the preview scroll" do
  it "walks the placeholder, not the raw bytes, when reveal is on over a binary pane" do
    with_store do |store|
      png_flow(store)
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response
      view.reveal = true
      # The renderer draws the "— binary body —" placeholder here (reveal_active? is false
      # for a binary DetailView), so ^F must search those lines, not the reveal space —
      # which is what the caret, the scroll bound and `y` walk too.
      view.detail_search_lines("IHDR").should be_empty
      view.detail_search_lines("binary body").should_not be_empty
      view.scroll_detail(10_000)
      view.detail_copy_text.should_not contain("IHDR") # the whole pane, and it is the placeholder
    end
  end

  it "paints the ⇧-selection in reveal mode, the way the plain body does" do
    with_store do |store|
      add_flow(store, "GET", "/t", 200, "text/plain")
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.reveal = true
      view.set_detail_focus(:body)
      view.detail_move(1, 0, selecting: true)
      view.detail_selection?.should be_true
      backend = MemoryBackend.new(80, 20)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 80, 20), focused: true)
      # ⇧↓ from the top selects the whole first line ("GET /t HTTP/1.1"); the caret alone
      # also wears accent_bg, so the assertion is on the band, not on one tinted cell.
      tinted = (0...20).sum { |y| (0...80).count { |x| backend.bg_at(x, y) == Gori::Tui::Theme.accent_bg } }
      tinted.should be >= "GET /t HTTP/1.1".size
    end
  end

  it "bounds the preview scroll by the projection it draws, so ↑ moves at once after an overshoot" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_store do |store|
        add_flow(store, "GET", "/p", 200, "text/plain")
        view = HistoryView.new
        view.reload(store)
        view.refresh_preview(store)
        view.set_preview_focus(:res)
        view.scroll_preview(500)
        last = view.preview_scroll_res
        last.should be < 500
        view.scroll_preview(-1)
        view.preview_scroll_res.should eq(last - 1)
        view.scroll_preview(-500)
        view.preview_scroll_res.should eq(0)
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end

  it "pages the list by the rows the last frame drew" do
    prev = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = false
      with_store do |store|
        add_flow(store, "GET", "/a", 200)
        view = HistoryView.new
        view.reload(store)
        rect = Rect.new(0, 0, 80, 24)
        view.render_list(Screen.new(MemoryBackend.new(80, 24)), rect)
        # bar + header + divider come off the top; two rows of overlap like the detail's page
        view.list_page_rows.should eq(24 - 3 - 2)
        view.start_query
        view.render_list(Screen.new(MemoryBackend.new(80, 24)), rect)
        view.list_page_rows.should eq(24 - 4 - 2) # one less while the suggestion row is up
      end
    ensure
      Gori::Settings.history_preview = prev
    end
  end
end

describe Gori::Tui::Keybind do
  it "maps termisu key events to verb chords" do
    ctrl_p = Termisu::Event::Key.new(Termisu::Input::Key::LowerP, Termisu::Input::Modifier::Ctrl)
    Keybind.from_event(ctrl_p).should eq(Gori::Verb::Chord.new("p", ctrl: true))

    enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
    Keybind.from_event(enter).should eq(Gori::Verb::Chord.new("enter"))

    up = Termisu::Event::Key.new(Termisu::Input::Key::Up)
    Keybind.from_event(up).should eq(Gori::Verb::Chord.new("up"))
  end
end

describe "HistoryView time column out of range" do
  # A `created_at` past year 9999 (an imported HAR with a `-23:59` offset on 9999-12-31, or a
  # foreign database) raised in `Time.unix` on every frame the row was drawn.
  it "draws a row whose instant Time cannot hold, in both time formats" do
    prev_pv, prev_tf = Gori::Settings.history_preview, Gori::Settings.history_time_format
    begin
      Gori::Settings.history_preview = false
      {"absolute", "relative"}.each do |fmt|
        Gori::Settings.history_time_format = fmt
        with_store do |store|
          store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 253_402_387_139_000_000_i64, scheme: "http", host: "h.test", port: 80,
            method: "GET", target: "/far", http_version: "HTTP/1.1",
            head: "GET /far HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
          view = HistoryView.new
          view.reload(store)
          backend = MemoryBackend.new(120, 12)
          view.render_list(Screen.new(backend), Rect.new(0, 0, 120, 12))
          (0...12).map { |y| backend.row(y) }.join("\n").should contain("/far")
        end
      end
    ensure
      Gori::Settings.history_preview = prev_pv
      Gori::Settings.history_time_format = prev_tf
    end
  end
end

# #1376: layout at the common narrow widths.
describe "HistoryView at 80–110 columns" do
  # At 80 columns the full `MM-DD HH:MM:SS` and METHOD kept their width while PATH got about
  # ten cells. TIME drops the date first, and HOST+PATH are held before the right cluster.
  it "drops TIME's date before it starves PATH" do
    prev = Gori::Settings.history_time_format
    Gori::Settings.history_time_format = "absolute"
    begin
      with_store do |store|
        add_flow(store, "GET", "/assets/logo-2x.svg", 200, "image/svg+xml")
        view = HistoryView.new
        view.reload(store)
        dated = /\d\d-\d\d \d\d:\d\d:\d\d/

        narrow = MemoryBackend.new(80, 12)
        view.render_list(Screen.new(narrow), Rect.new(2, 0, 76, 12)) # an 80-column body
        row = (0...12).map { |y| narrow.row(y) }.find!(&.includes?("/assets"))
        row.should contain("/assets/logo-2x.svg")
        row.should match(/\d\d:\d\d:\d\d/)
        row.should_not match(dated)

        wide = MemoryBackend.new(140, 12)
        view.render_list(Screen.new(wide), Rect.new(0, 0, 140, 12))
        (0...12).map { |y| wide.row(y) }.find!(&.includes?("/assets")).should match(dated)
      end
    ensure
      Gori::Settings.history_time_format = prev
    end
  end

  # The detail header row (pane chips, status word) used to run wider than a sub-110-column
  # pane, and the hint was drawn without a width, straight over the right `│`.
  it "keeps the detail header row inside the pane's right border" do
    with_store do |store|
      add_flow(store, "GET", "/x", 200, "text/plain")
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      [50, 80, 100].each do |w|
        b = MemoryBackend.new(w + 20, 16)
        inner = Rect.new(1, 1, w - 2, 14)
        view.render_detail(Screen.new(b), inner)
        b.row(inner.y)[inner.right..].strip.should eq("") # (w=#{w})
      end
      wide = MemoryBackend.new(160, 16)
      view.render_detail(Screen.new(wide), Rect.new(1, 1, 158, 14))
      wide.row(1).should contain("REQUEST")
    end
  end
end

# The interim 1xx heads an origin sent before the final response get a pane of their own,
# beside RESPONSE, and a footer line that says they exist.
describe "HistoryView — interim 1xx responses" do
  it "shows each interim head in the INTERIM pane and names them in the footer" do
    with_store do |store|
      id = add_flow(store, "GET", "/page")
      interims = Gori::Store::Interims.new
      interims.add(103, "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n".to_slice)
      interims.add(103, "HTTP/1.1 103 Early Hints\r\nLink: </late.js>; rel=preload\r\n\r\n".to_slice, relayed: false)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, interims: interims))
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      detail = MemoryBackend.new(100, 20)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 100, 20))
      detail.contains?("2 interim 1xx responses before this one").should be_true
      # The heads are the pane's content, not the REQUEST pane's (nor the footer's).
      detail.contains?("103 Early Hints").should be_false
      detail.contains?("</style.css>").should be_false

      view.set_detail_pane_public(:interim)
      view.detail_pane.should eq(:interim)
      detail = MemoryBackend.new(100, 20)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 100, 20))
      detail.contains?("HTTP/1.1 103 Early Hints").should be_true
      detail.contains?("Link: </style.css>; rel=preload").should be_true
      detail.contains?("Link: </late.js>; rel=preload").should be_true
      detail.contains?("not relayed to the client").should be_true # only the second head's marker
      (0...20).count { |y| detail.row(y).includes?("not relayed to the client") }.should eq(1)
    end
  end

  it "offers no INTERIM pane on a flow without one" do
    with_store do |store|
      add_flow(store, "GET", "/plain", 200)
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.set_detail_pane_public(:interim)
      view.detail_pane.should eq(:request)
    end
  end
end

# #1378: an Intercept edit leaves a trail in History, and a drop reads as the operator's own
# outcome rather than an upstream failure.
describe "HistoryView — Intercept edits and drops" do
  original = "GET /?id=1 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice

  it "marks an edited flow EDIT and shows the client's request in the ORIGINAL pane" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/?id=2", http_version: "HTTP/1.1",
        head: "GET /?id=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy, intercept_original: original))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      view = Gori::Tui::HistoryView.new
      view.reload(store)

      list = MemoryBackend.new(120, 8)
      view.render_list(Gori::Tui::Screen.new(list), Gori::Tui::Rect.new(0, 0, 120, 8))
      list.contains?("EDIT").should be_true

      view.open_detail(store).should be_true
      detail = MemoryBackend.new(100, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 100, 16))
      detail.contains?("edited at Intercept").should be_true
      detail.contains?("id=2").should be_true # REQUEST is what went upstream

      view.set_detail_pane_public(:original)
      view.detail_pane.should eq(:original)
      detail = MemoryBackend.new(100, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 100, 16))
      detail.contains?("ORIGINAL").should be_true
      detail.contains?("GET /?id=1 HTTP/1.1").should be_true
    end
  end

  # #1376 × #1378: the EDIT cell survives the 80-column column flex (SRC is granted right after
  # STA), and the extra ORIGINAL chip still leaves the detail header row inside the border.
  it "keeps EDIT and the ORIGINAL chip at 80 columns" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/account/settings?id=2", http_version: "HTTP/1.1",
        head: "GET /account/settings?id=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy, intercept_original: original))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      view = Gori::Tui::HistoryView.new
      view.reload(store)

      list = MemoryBackend.new(80, 8)
      view.render_list(Gori::Tui::Screen.new(list), Gori::Tui::Rect.new(2, 0, 76, 8)) # an 80-column body
      row = (0...8).map { |y| list.row(y) }.find!(&.includes?("/account"))
      row.should contain("/account/settings")
      row.should contain(" EDIT ")

      view.open_detail(store).should be_true
      view.set_detail_pane_public(:original)
      [60, 80].each do |w|
        b = MemoryBackend.new(w + 20, 16)
        inner = Gori::Tui::Rect.new(1, 1, w - 2, 14)
        view.render_detail(Gori::Tui::Screen.new(b), inner)
        b.row(inner.y).should contain(" ORIGINAL ")
        b.row(inner.y)[inner.right..].strip.should eq("") # (w=#{w})
        b.contains?("GET /?id=1 HTTP/1.1").should be_true
      end
    end
  end

  it "windows the pane chips instead of running them past the border" do
    # REQUEST, RESPONSE and ORIGINAL need 31 columns. On a narrower pane the last chip ran over
    # the `│` and off the frame; the strip shows a window that always holds the active pane.
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/?id=2", http_version: "HTTP/1.1",
        head: "GET /?id=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy, intercept_original: original))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      inner = Gori::Tui::Rect.new(1, 1, 26, 14)
      {:request => {" REQUEST ", " ORIGINAL "}, :original => {" ORIGINAL ", " REQUEST "}}.each do |pane, (shown, hidden)|
        view.set_detail_pane_public(pane)
        b = MemoryBackend.new(60, 16)
        view.render_detail(Gori::Tui::Screen.new(b), inner)
        b.row(inner.y).should contain(pane == :request ? "›" : "‹")        # which way the hidden panes are
        b.row(inner.y).should contain(shown)                               # the active pane is always in the window
        b.row(inner.y).should_not contain(hidden)                          # dropped whole, not clipped
        b.row(inner.y)[inner.right..].strip.should eq("")                  # nothing past the pane's edge
        view.detail_pane_at(inner, inner.right + 2, inner.y).should be_nil # nor a click target there
      end
    end
  end

  it "wraps what gori says about a flow instead of clipping it" do
    # The footer strip drew each sentence on one row, so on a pane narrower than the sentence
    # its end (the rule names, the advice) could not be read anywhere.
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/?id=2", http_version: "HTTP/1.1",
        head: "GET /?id=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy, intercept_original: original))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      wide = MemoryBackend.new(200, 16)
      view.render_detail(Gori::Tui::Screen.new(wide), Gori::Tui::Rect.new(0, 0, 200, 16))
      sentence = (0...16).map { |y| wide.row(y) }.find!(&.includes?("edited at Intercept")).strip
      tail = sentence[-12..]
      narrow = MemoryBackend.new(40, 16)
      view.render_detail(Gori::Tui::Screen.new(narrow), Gori::Tui::Rect.new(0, 0, 40, 16))
      sentence.size.should be > 38 # or this example proves nothing
      narrow.contains?(tail).should be_true

      # A pane too short for the wrapped rows keeps the one clipped row it always had, rather
      # than losing the sentence altogether.
      short = MemoryBackend.new(40, 7)
      view.render_detail(Gori::Tui::Screen.new(short), Gori::Tui::Rect.new(0, 0, 40, 7))
      short.contains?(sentence[0, 20]).should be_true
      short.contains?(tail).should be_false
    end
  end

  # A response edited at Intercept is the operator's, not the origin's: the row says EDIT (not
  # PROXY, and not RULE when a rule also touched it), the footer names the side, and ORIGINAL
  # RESP holds what the origin sent.
  it "marks an edited response EDIT and shows the origin's response in ORIGINAL RESP" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/resp", http_version: "HTTP/1.1",
        head: "GET /resp HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      resp = Gori::Store::CapturedResponse.new(flow_id: id, status: 100,
        head: "HTTP/1.1 100 Edited\r\nContent-Length: 6\r\n\r\n".to_slice, body: "edited".to_slice)
      resp.intercept_original = "HTTP/1.1 200 FromOrigin\r\nContent-Length: 6\r\n\r\norigin".to_slice
      hits = [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 9_i64)]
      resp.rewrite = Gori::Store::Rewrite.new(hits, "HTTP/1.1 200 FromOrigin\r\n\r\n".to_slice)
      store.update_response(resp)
      store.flush
      view = Gori::Tui::HistoryView.new
      view.reload(store)

      list = MemoryBackend.new(120, 8)
      view.render_list(Gori::Tui::Screen.new(list), Gori::Tui::Rect.new(0, 0, 120, 8))
      row = (0...8).map { |y| list.row(y) }.find!(&.includes?("/resp"))
      row.should contain(" EDIT ")
      row.should_not contain(" RULE ")

      view.open_detail(store).should be_true
      detail = MemoryBackend.new(140, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 140, 16))
      detail.contains?("response edited at Intercept — the origin's original response is in ORIGINAL RESP").should be_true
      detail.contains?("the bytes before are in ORIGINAL RESP").should be_true

      view.set_detail_pane_public(:original)
      view.detail_pane.should eq(:request) # the request was not edited: no ORIGINAL
      view.set_detail_pane_public(:original_resp)
      view.detail_pane.should eq(:original_resp)
      detail = MemoryBackend.new(140, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 140, 16))
      detail.contains?("200 FromOrigin").should be_true
      detail.contains?("origin").should be_true
    end
  end

  # Loop #7: an edited request beside a response rule. ORIGINAL holds the client's request, so the
  # rule's sentence points at ORIGINAL RESP, where the pre-rule response is.
  it "points a response rule's note at ORIGINAL RESP when the request was edited" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/?id=2", http_version: "HTTP/1.1",
        head: "GET /?id=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy, intercept_original: original))
      resp = Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nX-Frame-Options: DENY\r\n\r\n".to_slice)
      resp.rewrite = Gori::Store::Rewrite.new([Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 4_i64)],
        "HTTP/1.1 200 OK\r\n\r\n".to_slice)
      store.update_response(resp)
      store.flush
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      detail = MemoryBackend.new(160, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 160, 16))
      note = (0...16).map { |y| detail.row(y) }.find!(&.includes?("rewritten by Match&Replace")).strip
      note.should end_with("— the bytes before are in ORIGINAL RESP")
      detail.contains?("! edited at Intercept — the client's original request is in ORIGINAL").should be_true
    end
  end

  it "offers no ORIGINAL pane on a flow nobody edited" do
    with_store do |store|
      add_flow(store, "GET", "/plain", 200)
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.set_detail_pane_public(:original)
      view.detail_pane.should eq(:request)
    end
  end

  it "says a dropped request was dropped at Intercept, not that the upstream failed" do
    with_store do |store|
      id = add_flow(store, "GET", "/nope")
      store.update_response(Gori::FlowMapper.aborted_response(id, Gori::Interceptor::DROP_REQUEST_REASON))
      view = Gori::Tui::HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.set_detail_pane_public(:response)
      detail = MemoryBackend.new(100, 16)
      view.render_detail(Gori::Tui::Screen.new(detail), Gori::Tui::Rect.new(0, 0, 100, 16))
      detail.contains?("dropped at Intercept: the request was never sent upstream").should be_true
      detail.contains?("upstream error").should be_false
    end
  end
end

# #1588 — the MESSAGES pane narrowed to the ^F query, in SQL, past the loaded window.
describe "Gori::Tui::HistoryView MESSAGES narrow" do
  it "shows only the matching messages, including ones older than the window, and restores" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
        method: "GET", target: "/s", http_version: "HTTP/1.1",
        head: "GET /s HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 101,
        head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice, duration_us: 1_i64))
      store.insert_ws_message(id, "out", 1, "needle-oldest".to_slice)
      (HistoryView::DETAIL_LOG_CAP + 1).times { store.insert_ws_message(id, "in", 1, "x".to_slice) }

      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_ws_narrow(store).should contain("MESSAGES pane") # not on the pane yet
      2.times { view.toggle_pane }                                 # REQUEST → RESPONSE → MESSAGES
      view.messages_pane?.should be_true
      view.toggle_ws_narrow(store).should contain("^F first")

      view.search_hl = "NEEDLE"
      view.search_hl = "" # the prompt closes; the narrow still takes the last query
      view.toggle_ws_narrow(store).should eq("messages: 1 of #{HistoryView::DETAIL_LOG_CAP + 2} match “NEEDLE”")
      view.detail_search_lines("needle-oldest").size.should eq(1)

      store.insert_ws_message(id, "in", 1, "unrelated-new".to_slice)
      store.insert_ws_message(id, "in", 1, "needle-new".to_slice)
      view.refresh_detail(store).should be_true
      view.detail_search_lines("needle-new").size.should eq(1)
      view.detail_search_lines("unrelated-new").should be_empty
      copied = view.detail_copy_all
      copied.should contain("needle-oldest")
      copied.should contain("needle-new")
      copied.should_not contain("unrelated-new")
      view.@detail_ws_total.should eq(2)
      view.@ws_narrow_of.should eq(HistoryView::DETAIL_LOG_CAP + 4)

      view.toggle_ws_narrow(store).should eq("messages: showing all #{HistoryView::DETAIL_LOG_CAP + 4}")
      view.detail_search_lines("needle-oldest").should be_empty # outside the newest window again

      # The query belongs to the flow it was typed on: reopened, the narrow asks for a new one.
      view.close_detail
      view.open_detail(store).should be_true
      2.times { view.toggle_pane }
      view.toggle_ws_narrow(store).should contain("^F first")

      # A WebSocket rule records its hits, not the messages before, so no ORIGINAL is promised.
      store.record_rule_hits(id, Gori::Store::RuleTarget::Response,
        [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 7_i64)])
      store.flush
      view.close_detail
      view.reload(store)
      view.open_detail(store).should be_true
      screen = MemoryBackend.new(120, 20)
      view.render_detail(Gori::Tui::Screen.new(screen), Gori::Tui::Rect.new(0, 0, 120, 20))
      screen.contains?("rewritten by Match&Replace").should be_true
      screen.contains?("in ORIGINAL").should be_false
    end
  end
end

# The detail body's scroll gauge (┃ on the right border) has to follow the body in every mode
# the Repeater draws one in: hex (^X), reveal (b), and a body that overflows only by wrapping.
private def gauge_flow(store, body : String, ctype : String = "text/plain") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
    method: "GET", target: "/g", http_version: "HTTP/1.1",
    head: "GET /g HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: #{ctype}\r\n\r\n".to_slice,
    body: body.to_slice, content_type: ctype))
  id
end

private def gauge_drawn?(view : HistoryView) : Bool
  b = MemoryBackend.new(80, 14)
  view.render_detail(Screen.new(b), Rect.new(0, 0, 80, 14))
  (0...14).any? { |y| b.row(y).includes?('┃') }
end

describe "HistoryView detail scroll gauge" do
  it "is drawn in hex and reveal modes and when only the wrap overflows" do
    prev = Gori::Settings.wrap_lines?
    begin
      Gori::Settings.wrap_lines = true
      with_store do |store|
        gauge_flow(store, (1..60).map { |i| "line #{i}" }.join('\n'))
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        view.toggle_pane # request -> response
        gauge_drawn?(view).should be_true
        view.toggle_detail_hex
        gauge_drawn?(view).should be_true
        view.toggle_detail_hex
        view.reveal = true
        gauge_drawn?(view).should be_true
      end
      with_store do |store|
        gauge_flow(store, "x" * 2000) # one line, far more rows than the pane once wrapped
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        view.toggle_pane
        gauge_drawn?(view).should be_true
      end
    ensure
      Gori::Settings.wrap_lines = prev
    end
  end
end

describe "HistoryView#pretty_missing?" do
  it "is true only while pretty is on over a body it does not reflow" do
    with_store do |store|
      gauge_flow(store, "plain words, nothing to reflow")
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane # request -> response
      view.pretty = false
      view.pretty_missing?.should be_false
      view.pretty = true
      view.pretty_missing?.should be_true
    end
    with_store do |store|
      gauge_flow(store, %({"a":[1,2]}), "application/json")
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.toggle_pane
      view.pretty = true
      view.pretty_missing?.should be_false
    end
  end
end

# #1817: a browser's h2 request splits `cookie` per cookie (RFC 9113 §8.2.3). Pretty folds
# the run into one line for reading; off shows the fields as captured.
describe "HistoryView h2 cookie folding" do
  it "folds split h2 cookies under pretty and shows them raw when off" do
    with_store do |store|
      head = "GET / HTTP/2\r\nHost: h2.test\r\ncookie: a=1\r\ncookie: b=2\r\n\r\n"
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h2.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/2",
        head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      rect = Rect.new(0, 0, 120, 20)

      view.pretty = true
      on = MemoryBackend.new(120, 20)
      view.render_detail(Screen.new(on), rect)
      on.contains?("cookie: a=1; b=2").should be_true
      view.pretty_missing?.should be_false

      view.pretty = false
      off = MemoryBackend.new(120, 20)
      view.render_detail(Screen.new(off), rect)
      off.contains?("cookie: a=1; b=2").should be_false
      off.contains?("cookie: b=2").should be_true
    end
  end

  it "never folds an HTTP/1.1 request: a repeated Cookie there is the client's anomaly" do
    with_store do |store|
      # The request line says HTTP/2, but the flow went over HTTP/1.1: the recorded version decides.
      head = "GET / HTTP/2\r\nHost: h1.test\r\ncookie: a=1\r\ncookie: b=2\r\n\r\n"
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "h1.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      view = HistoryView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.pretty = true
      backend = MemoryBackend.new(120, 20)
      view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 20))
      backend.contains?("cookie: a=1; b=2").should be_false
      backend.contains?("cookie: b=2").should be_true
    end
  end
end

describe "History detail text search" do
  it "distinguishes a hex dump from its searchable text view" do
    with_store do |store|
      id = add_flow(store, "GET", "/find-me")
      view = HistoryView.new
      view.open_detail_id(id, store).should be_true
      view.hex_view?.should be_false
      view.detail_search_lines("find-me").should eq([0])
      view.toggle_detail_hex
      view.hex_view?.should be_true
      view.detail_search_lines("find-me").should be_empty
      view.toggle_detail_hex
      view.detail_search_lines("find-me").should eq([0])
    end
  end
end

# A selected line is tinted cluster by cluster. Each step used to re-derive the cluster's edge
# and slice by char index, and both walk a non-ASCII line from byte 0, so a selected minified
# body with one `é` in it cost O(line²) per frame (seconds at 24k chars, unwrapped).
describe "HistoryView selection tint on a long non-ASCII line" do
  it "paints one frame of a selected line in linear time" do
    prev = Gori::Settings.wrap_lines?
    begin
      Gori::Settings.wrap_lines = false
      with_store do |store|
        body = %(var s="café";) + "a" * 24_000
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_700_000_000_000_000_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/app.js", http_version: "HTTP/1.1",
          head: "GET /app.js HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n".to_slice,
          body: body.to_slice, content_type: "application/javascript"))
        view = HistoryView.new
        view.reload(store)
        view.open_detail(store).should be_true
        view.toggle_pane if view.detail_pane != :response
        backend = MemoryBackend.new(120, 30)
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 30))
        3.times { view.detail_move(1, 0) }
        view.detail_select_line
        view.detail_selection?.should be_true
        backend = MemoryBackend.new(120, 30)
        t0 = Time.instant
        view.render_detail(Screen.new(backend), Rect.new(0, 0, 120, 30))
        elapsed = Time.instant - t0
        tinted = backend.bg_grid.sum(&.count(Theme.accent_bg))
        tinted.should be > 40        # the selected line is still tinted across the pane
        elapsed.should be < 1.second # ~4 s before the forward walk, a few ms after
      end
    ensure
      Gori::Settings.wrap_lines = prev
    end
  end
end

describe "History list scrollbar" do
  it "drags to the last row without opening it and keeps the viewport there on redraw" do
    with_store do |store|
      40.times { |i| add_flow(store, "GET", "/#{i}") }
      view = HistoryView.new
      view.reload(store)
      view.select_row(0)
      bars = Scrollbars.new
      backend = MemoryBackend.new(100, 10)
      screen = Screen.new(backend)
      screen.scrollbars = bars
      rect = Rect.new(0, 0, 99, 10)
      view.render_list(screen, rect)
      first = (0...10).find { |y| backend.grid[y][99] == '┃' }.not_nil!
      bars.press(98, first + 1) { fail "press on thumb" }.should be_true
      view.selected_index.should eq(0)
      bars.drag(9)
      view.selected_index.should eq(39)
      view.detail_flow_id.should be_nil
      bars.clear
      view.render_list(screen, rect)
      backend.grid[9][99].should eq('┃')
      bars.drag(first + 1)
      view.selected_index.should eq(0)
    end
  end
end

private def history_frame(view : HistoryView, width = 160)
  backend = MemoryBackend.new(width, 12)
  view.render_list(Screen.new(backend), Rect.new(0, 0, width, 12))
  backend
end

describe "HistoryView repeated renders" do
  it "updates optional columns after a resize, a bar edit and a saved view change" do
    view = HistoryView.new
    view.set_query("ttfb:>10ms")
    view.set_view(Gori::SavedViews::View.new("1", "Recent", "cache:hit", "project"))
    history_frame(view, 72).row(1).should_not contain("TTFB")
    header = history_frame(view).row(1)
    header.should contain("TTFB")
    header.should contain("CACHE")
    view.set_query("ttfb~10")
    history_frame(view).row(1).should_not contain("TTFB")
    view.set_view(Gori::SavedViews::View.new("1", "Recent", "ttfb:>5ms", "project"))
    header = history_frame(view).row(1)
    header.should contain("TTFB")
    header.should_not contain("CACHE")
    view.set_view(nil)
    history_frame(view).row(1).should_not contain("TTFB")
  end

  it "reuses query colours only while the text, mode and palette match" do
    old = Theme.active_name
    begin
      Theme.apply("goridark")
      view = HistoryView.new
      view.set_query("plain")
      history_frame(view).fg_at(3, 0).should eq(Theme.text)
      colors = view.@query_colors.not_nil!
      history_frame(view)
      view.@query_colors.not_nil!.same?(colors).should be_true
      view.start_query
      history_frame(view).fg_at(1 + HistoryView::QUERY_PREFIX.size, 0).should eq(Theme.text_bright)
      view.stop_query
      view.set_query("host:example.test")
      history_frame(view).fg_at(3, 0).should eq(Theme.syn_header)
      Theme.apply("goriday")
      history_frame(view).fg_at(3, 0).should eq(Theme.syn_header)
    ensure
      Theme.apply(old)
    end
  end

  it "recounts hidden marks after a trim, gesture, filter replacement and unmark" do
    with_store do |store|
      oldest = add_flow(store, "GET", "/old", 200)
      add_flow(store, "GET", "/middle", 200)
      view = HistoryView.new(max_rows: 2, trim_slack: 0)
      view.reload(store)
      view.mark_all
      view.marked_hidden_count.should eq(0)
      id = add_flow(store, "GET", "/new", 204)
      view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
      view.marked_hidden_count.should eq(1)
      view.select_row(0)
      view.extend_marks(1)
      view.marked_hidden_count.should eq(1)
      view.end_mark_gesture
      view.marked_hidden_count.should eq(1)
      view.set_query("status:204")
      view.reload(store)
      view.marked_hidden_count.should eq(2)
      view.unmark_ids([oldest])
      view.marked_hidden_count.should eq(1)
      view.set_query("")
      view.reload(store)
      view.marked_hidden_count.should eq(0)
    end
  end

  it "keeps sparse marks by id in either order and after a ranking replaces the page" do
    previous = Gori::Settings.history_list_order
    begin
      rows = Array.new(40) do |i|
        Gori::Store::FlowRow.new((40 - i).to_i64, 1_i64, "https", "GET", "example.test", 443,
          "/#{i}", 200, 10_i64, Gori::Store::FlowState::Complete)
      end
      view = HistoryView.new
      %w[newest oldest].each do |order|
        Gori::Settings.history_list_order = order
        view.apply_search(HistoryView::SearchResult.new(rows.dup, nil, false, nil))
        view.select_row(view.row_index(40_i64).not_nil!)
        view.toggle_mark if view.mark_count == 0
        view.marked_hidden_count.should eq(0)
        view.apply_search(HistoryView::SearchResult.new(rows[1..], nil, false, nil))
        view.marked_hidden_count.should eq(1)
      end
      view.set_rank(Gori::Store::Rank::Slowest)
      view.apply_search(HistoryView::SearchResult.new(rows.rotate(5), nil, false, nil))
      view.marked_hidden_count.should eq(0)
    ensure
      Gori::Settings.history_list_order = previous
    end
  end

  it "retains only derived paths and a bounded number of them across page replacements" do
    view = HistoryView.new(max_rows: 2)
    5.times do |i|
      row = Gori::Store::FlowRow.new(i.to_i64, i.to_i64, "https", "GET", "example.test", 443,
        "HTTPS://example.test/page#{i}", 200, 10_i64, Gori::Store::FlowState::Complete)
      view.apply_search(HistoryView::SearchResult.new([row], nil, false, nil))
      history_frame(view).row(3).should contain("/page#{i}")
      view.@path_memo.size.should be <= 2
    end
    view.forget_all_row_memos
    row = Gori::Store::FlowRow.new(6_i64, 6_i64, "https", "GET", "example.test", 443,
      "/local", 200, 10_i64, Gori::Store::FlowState::Complete)
    view.apply_search(HistoryView::SearchResult.new([row], nil, false, nil))
    history_frame(view).row(3).should contain("/local")
    view.@path_memo.should be_empty
  end

  it "shares second-resolution timestamps without crossing the epoch or mixing widths" do
    prev = Gori::Settings.history_time_format
    begin
      Gori::Settings.history_time_format = "absolute"
      view = HistoryView.new
      rows = [-1_i64, 0_i64, 999_999_i64].map_with_index do |stamp, i|
        Gori::Store::FlowRow.new((3 - i).to_i64, stamp, "https", "GET", "example.test", 443,
          "/#{i}", 200, 10_i64, Gori::Store::FlowState::Complete)
      end
      view.apply_search(HistoryView::SearchResult.new(rows, nil, false, nil))
      {160, 80}.each do |width|
        frame = history_frame(view, width)
        format = width == 160 ? Gori::LocalTime::LIST : "%H:%M:%S"
        view.rows.each_with_index do |row, i|
          frame.row(3 + i).should contain(Gori::LocalTime.format(row.created_at, format))
        end
      end
      view.@time_memo.size.should eq(2)
      view.@short_time_memo.size.should eq(2)
    ensure
      Gori::Settings.history_time_format = prev
    end
  end
end

private class DetailScrollBackend < MemoryBackend
  getter shifts = [] of Int32

  def hint_scroll(top : Int32, height : Int32, lines : Int32) : Nil
    @shifts << lines unless lines.zero?
  end
end

describe "History detail navigation" do
  it "keeps the evidence count and discards logs from a previously open row" do
    with_store do |store|
      first = gauge_flow(store, "hello")
      second = gauge_flow(store, "world")
      store.insert_ws_message(first, "out", 1, "sample".to_slice)
      issue = store.insert_issue("note", Gori::Store::Severity::Low, "h.test", nil)
      store.freeze_evidence(issue, Gori::Evidence.from_flow(store.get_flow(first).not_nil!))
      view = HistoryView.new
      view.open_detail_id(first, store).should be_true
      view.@detail_frozen.should eq(1)
      view.@detail_ws_total.should eq(1)
      view.open_detail_id(second, store).should be_true
      view.@detail_frozen.should eq(0)
      view.@detail_ws.should be_nil
      view.@detail_ws_total.should eq(0)
      view.@detail_interims.should be_nil
    end
  end

  it "matches the displayed line search and copy semantics across mixed bodies" do
    with_store do |store|
      view = HistoryView.new
      view.pretty = false
      body = "aAaAa\r\r\nxKK İt 한글\n🍵HELLO\n\n" + "AbC" * 30 + "\n"
      view.open_detail_id(gauge_flow(store, body), store).should be_true
      view.set_detail_pane_public(:response)
      text = view.detail_copy_all
      text.should end_with("aAaAa\nxKK İt 한글\n🍵HELLO\n\n" + "AbC" * 30 + "\n")
      lines = text.split('\n')
      {"AA", "K", "i", "t", "한글", "hello", "abC" * 12, "\r", "\n", "absent"}.each do |q|
        hits = Wrap.search_hits(lines.size, q) { |i| Wrap::SearchLine.new(lines[i]) }
        view.detail_search_hits(q).should eq(hits)
        view.detail_search_lines(q).should eq(hits.map(&.[0]).uniq!)
      end
      view.reveal = true
      view.detail_copy_all.should end_with(body)
      view.detail_search_hits("\r").should_not be_empty
      view.toggle_detail_hex
      view.detail_search_lines("hello").should be_empty
      view.detail_search_hits("hello").should be_empty
    end
  end

  it "uses the last painted viewport for wheel shifts and resets it on a pane change" do
    wrap, split = Gori::Settings.wrap_lines?, Gori::Settings.history_split_detail?
    begin
      Gori::Settings.wrap_lines = true
      Gori::Settings.history_split_detail = false
      with_store do |store|
        view = HistoryView.new
        backend = DetailScrollBackend.new(84, 18)
        screen = Screen.new(backend)
        rect = Rect.new(1, 1, 82, 16)
        draw = -> { view.render_detail(screen, rect) }
        id = gauge_flow(store, (1..800).join('\n') { |i| "row-#{i} 한글 " + ("x" * 135) })
        view.open_detail_id(id, store).should be_true
        view.set_detail_pane_public(:response)
        view.search_hl = "row"
        draw.call
        view.detail_scroll_view(1)
        view.detail_scroll_view(2)
        draw.call
        draw.call
        view.detail_scroll_view(-1)
        draw.call
        backend.shifts.should eq([3, -1])
        view.@detail_wrap.has_key?(799).should be_false
        view.@short_scans.should_not be_nil
        view.search_hl = ""
        view.@short_scans.should be_nil
        view.reveal = true
        draw.call
        view.detail_scroll_view(1)
        draw.call
        view.toggle_detail_hex
        draw.call
        view.scroll_detail(2)
        draw.call
        backend.shifts.should eq([3, -1, 1, 2])
        view.set_detail_pane_public(:request)
        view.@detail_page.should be_nil
        view.@reveal_lines.should be_nil
        view.@detail_slices.should be_nil
        view.@detail_text.should be_empty
        view.@detail_hex_bytes.should be_nil
      end
    ensure
      Gori::Settings.wrap_lines = wrap
      Gori::Settings.history_split_detail = split
    end
  end
end
