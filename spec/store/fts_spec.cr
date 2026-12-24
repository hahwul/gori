require "../support/store"

private def fts_store(retention = 0, prune_interval = Gori::Store::PRUNE_INTERVAL, &)
  path = File.tempname("gori-fts-spec", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil, retention_flows: retention, prune_interval: prune_interval)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def req_with_body(target : String, body : String?, method = "GET", ct : String? = nil)
  head = String.build do |io|
    io << method << " " << target << " HTTP/1.1\r\nHost: h.test\r\n"
    io << "Content-Type: " << ct << "\r\n" if ct
    io << "\r\n"
  end
  Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
    method: method, target: target, http_version: "HTTP/1.1",
    head: head.to_slice, body: body.try(&.to_slice), source: Gori::FlowSource::Kind::Proxy)
end

private def resp_with_body(id : Int64, body : String?, ct = "text/html", status = 200)
  Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} OK\r\n\r\n".to_slice,
    body: body.try(&.to_slice), content_type: ct)
end

private def body_hits(store, term : String) : Array(Int64)
  store.search(Gori::QL.parse("body:#{term}"), 10).map(&.id)
end

# A QL::Filter whose raw SQL is syntactically invalid, so SQLite raises at query
# time (the FTS/complex-phrase failure mode the raise_on_error flag guards). Built
# directly since QL.parse only emits valid SQL.
private def broken_filter : Gori::QL::Filter
  Gori::QL::Filter.new("host GLOB (", [] of DB::Any)
end

describe "query error handling (raise_on_error)" do
  it "search swallows a failed query to [] by default, but re-raises when asked" do
    fts_store do |store|
      store.search(broken_filter, 10).should eq([] of Gori::Store::FlowRow)
      expect_raises(Exception) { store.search(broken_filter, 10, raise_on_error: true) }
    end
  end

  it "sitemap_entries swallows a failed query to [] by default, but re-raises when asked" do
    fts_store do |store|
      store.sitemap_entries(broken_filter).should be_empty
      expect_raises(Exception) { store.sitemap_entries(broken_filter, raise_on_error: true) }
    end
  end
end

describe "contentless FTS (V24)" do
  it "indexes the request body while Pending (before any response)" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/a", "alpharequesttoken"))
      store.flush
      body_hits(store, "alpharequesttoken").should eq([id])
    end
  end

  it "indexes the response body after update AND keeps the request body searchable" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/b", "betarequesttoken", method: "POST"))
      store.update_response(resp_with_body(id, "gammaresponsetoken"))
      store.flush
      body_hits(store, "gammaresponsetoken").should eq([id]) # response side re-indexed
      body_hits(store, "betarequesttoken").should eq([id])   # request side survived the rewrite
    end
  end

  it "supports substring matching (the reason we keep the trigram tokenizer)" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/s", nil))
      store.update_response(resp_with_body(id, %({"api":"mysupersecretvalue"})))
      store.flush
      body_hits(store, "supersecret").should eq([id]) # matches inside the word
    end
  end

  # FTS_INDEX_MAX is an indexing-work budget (~30µs per indexed KiB), so it is deliberately
  # far below the capture body cap. That makes the recall boundary a real, user-visible
  # property: pin BOTH sides of it here so a future change to the constant has to face what
  # it costs — and so the documented escape hatch (`body~` scans the whole stored BLOB) is
  # proven to still reach past the cap.
  it "indexes only the first FTS_INDEX_MAX body bytes, leaving the rest to body~" do
    fts_store do |store|
      cap = Gori::Store::FTS_INDEX_MAX
      # Both markers are >=3 chars (so `body:` takes the trigram path, not the LIKE
      # fallback) and are placed clear of the cut so neither straddles the boundary.
      body = "beforethecapmarker" + ("x" * cap) + "afterthecapmarker"
      id = store.insert_flow(req_with_body("/big", nil))
      store.update_response(resp_with_body(id, body))
      store.flush

      body_hits(store, "beforethecapmarker").should eq([id])
      body_hits(store, "afterthecapmarker").should be_empty # past the cap: not in the index
      # ...but still in the stored bytes, so the regex form finds it.
      store.search(Gori::QL.parse("body~afterthecapmarker"), 10).map(&.id).should eq([id])
    end
  end

  # gori stores the wire form, and the index read it as it was: a word on a chunk boundary had a
  # chunk-size line through the middle and matched neither half.
  it "finds a word a chunk boundary cuts, and what follows the last chunk" do
    fts_store do |store|
      chunked = "content-type: text/html\r\ntransfer-encoding: chunked\r\n"
      wire = "8\r\nxx split\r\n8;e=1\r\ntoken yy\r\n0\r\n\r\nGET /smuggledtail"
      id = store.insert_flow(req_with_body("/chunked", nil))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\n#{chunked}\r\n".to_slice, body: wire.to_slice, content_type: "text/html"))
      post = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80, method: "POST", target: "/up",
        http_version: "HTTP/1.1", source: Gori::FlowSource::Kind::Proxy,
        head: "POST /up HTTP/1.1\r\n#{chunked}\r\n".to_slice, body: "3\r\nreq\r\n5\r\nsplit\r\n0\r\n\r\n".to_slice))
      store.flush
      body_hits(store, "splittoken").should eq([id])
      body_hits(store, "smuggledtail").should eq([id])
      body_hits(store, "reqsplit").should eq([post])
      # `body~` still reads the stored bytes.
      store.search(Gori::QL.parse("body~splittoken"), 10).should be_empty
    end
  end

  it "skips a binary response body (never indexed)" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/c", nil))
      store.update_response(resp_with_body(id, "binaryonlytoken", ct: "application/octet-stream"))
      store.flush
      body_hits(store, "binaryonlytoken").should be_empty
    end
  end

  it "skips a content-encoded (compressed) response body — unsearchable and index-bloating" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/gz", nil))
      # A text content type, but Content-Encoding present ⇒ the stored body is compressed
      # wire bytes: high-entropy (trigram-index bloat) and impossible to body-search for
      # readable text. It must be skipped like a binary body.
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-encoding: gzip\r\n\r\n".to_slice,
        body: "compressedbodytoken".to_slice, content_type: "text/html", content_encoding: "gzip"))
      store.flush
      body_hits(store, "compressedbodytoken").should be_empty
    end
  end

  it "skips a content-encoded request body too" do
    fts_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "POST", target: "/up", http_version: "HTTP/1.1",
        head: "POST /up HTTP/1.1\r\nHost: h.test\r\ncontent-encoding: gzip\r\n\r\n".to_slice,
        body: "gzreqtoken".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.flush
      body_hits(store, "gzreqtoken").should be_empty
    end
  end

  it "still indexes an identity/uncompressed text response (regression guard)" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/id", nil))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-encoding: identity\r\n\r\n".to_slice,
        body: "identitybodytoken".to_slice, content_type: "text/html", content_encoding: "identity"))
      store.flush
      body_hits(store, "identitybodytoken").should eq([id]) # identity ⇒ NOT skipped
    end
  end

  it "removes FTS rows on prune (contentless range delete leaves no dangling match)" do
    fts_store(retention: 5, prune_interval: 10) do |store|
      first = store.insert_flow(req_with_body("/old", "prunedbodytoken"))
      (2..12).each { |i| store.insert_flow(req_with_body("/#{i}", "keeptoken#{i}")) }
      store.flush
      store.flow_row(first).should be_nil                 # oldest flow pruned
      body_hits(store, "prunedbodytoken").should be_empty # …and its FTS row with it
    end
  end

  it "is idempotent when the response is recorded twice (last write wins)" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/d", nil))
      store.update_response(resp_with_body(id, "firsttoken"))
      store.update_response(resp_with_body(id, "secondtoken"))
      store.flush
      body_hits(store, "secondtoken").should eq([id])
      body_hits(store, "firsttoken").should be_empty # no stale posting, no dup-rowid error
    end
  end

  # --- off-commit indexing (V4 / fts_dirty) ---------------------------------------------
  #
  # The point of the flag is that "captured" and "searchable" are now two events. Everything
  # below pins the seam: that the gap is REPORTED rather than silent, that it always closes,
  # and that nothing else the store does (prune, clear, a rolled-back index) can strand a row
  # dirty-but-unsearchable or indexed-but-stale.

  it "leaves a captured flow searchable only after indexing, and SAYS so meanwhile" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/async", "deferredbodytoken"))
      store.update_response(resp_with_body(id, "deferredresptoken"))
      # The row is committed and fully readable as a projection...
      store.flow_row(id).should_not be_nil
      # ...while the backlog reports the flow whose index has not landed yet. (Nothing has
      # driven the writer's idle path here, so the dirty row is still waiting.)
      store.fts_backlog.should eq(1)

      store.flush # the barrier includes the index drain
      store.fts_backlog.should eq(0)
      body_hits(store, "deferredbodytoken").should eq([id]) # request side
      body_hits(store, "deferredresptoken").should eq([id]) # response side, same pass
    end
  end

  it "reports an empty backlog once drained, and re-dirties on a later response" do
    fts_store do |store|
      id = store.insert_flow(req_with_body("/redirty", "firstpasstoken"))
      store.flush
      store.fts_backlog.should eq(0)

      # A response landing after the row was indexed must mark it stale again — otherwise the
      # response body would never be searchable for a flow the indexer had already visited.
      store.update_response(resp_with_body(id, "secondpasstoken"))
      store.fts_backlog.should eq(1)
      store.flush
      body_hits(store, "secondpasstoken").should eq([id])
      body_hits(store, "firstpasstoken").should eq([id]) # the request side survived the re-index
    end
  end

  it "index_pending! drains every dirty flow, not just one batch" do
    fts_store do |store|
      # More flows than FTS_BATCH, so a single-batch drain would leave a remainder behind.
      n = Gori::Store::FTS_BATCH * 2 + 3
      # Zero-padded so no token is a SUBSTRING of another — trigram matching is substring
      # matching, and "batchtoken1" would otherwise also hit batchtoken10..19.
      tok = ->(i : Int32) { "batchtoken#{i.to_s.rjust(3, '0')}" }
      ids = (1..n).map { |i| store.insert_flow(req_with_body("/b#{i}", tok.call(i))) }
      store.index_pending!.should be >= n
      store.fts_backlog.should eq(0)
      body_hits(store, tok.call(n)).should eq([ids.last])  # past the first batch
      body_hits(store, tok.call(1)).should eq([ids.first]) # and the first batch too
    end
  end

  it "finishes a backlog left behind by a previous process (durable across reopen)" do
    path = File.tempname("gori-fts-reopen", ".db")
    begin
      # First store: capture WITHOUT ever letting the indexer run, then abandon it the way a
      # killed process would — the dirty flag is what makes those flows recoverable at all.
      db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
      Gori::Store::Schema.migrate!(db)
      store = Gori::Store.new(db, nil, retention_flows: 0)
      id = store.insert_flow(req_with_body("/crash", "survivorbodytoken"))
      store.fts_backlog.should eq(1)
      store.close

      db2 = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
      store2 = Gori::Store.new(db2, nil, retention_flows: 0)
      begin
        store2.fts_backlog.should eq(1) # the backlog was in the db, not in the dead process
        store2.index_pending!.should eq(1)
        store2.search(Gori::QL.parse("body:survivorbodytoken"), 10).map(&.id).should eq([id])
      ensure
        store2.close
      end
    ensure
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "drops a still-dirty flow's backlog entry when the flow is deleted" do
    fts_store do |store|
      keep = store.insert_flow(req_with_body("/keep", "keptbodytoken"))
      doomed = store.insert_flow(req_with_body("/doomed", "doomedbodytoken"))
      store.fts_backlog.should eq(2)
      # Deleted BEFORE it was ever indexed: the pending re-index must go with the row, not
      # resurrect as an FTS entry for a rowid that no longer exists.
      store.delete_flow(doomed)
      store.flush
      store.fts_backlog.should eq(0)
      body_hits(store, "doomedbodytoken").should be_empty
      body_hits(store, "keptbodytoken").should eq([keep])
    end
  end

  it "clears the backlog with the flows on clear_flows" do
    fts_store do |store|
      store.insert_flow(req_with_body("/x", "clearedbodytoken"))
      store.fts_backlog.should eq(1)
      store.clear_flows
      store.flush
      store.fts_backlog.should eq(0)
      body_hits(store, "clearedbodytoken").should be_empty
    end
  end

  it "keeps NO shadow content copy (the disk win of contentless)" do
    fts_store do |store|
      store.insert_flow(req_with_body("/e", "sometoken"))
      store.flush
      names = [] of String
      store.@db.query("SELECT name FROM sqlite_master WHERE name LIKE 'flows_fts%'") do |rs|
        rs.each { names << rs.read(String) }
      end
      names.should_not contain("flows_fts_content") # present only for content-storing FTS5
    end
  end

  # The indexer decides the skip from heads + content_type BEFORE it fetches a body, so it never
  # copies out an image or a gzip stream it would drop. Differential against the one-read rule it
  # replaced: every flow's capped bodies run through `Store.body_fts_text` into a twin contentless
  # table, and the two indexes must hold exactly the same (term, row, column, offset) instances.
  it "indexes exactly what the single-read rule would, across text, binary and compressed bodies" do
    fts_store do |store|
      big = "headofbigbody" + ("y" * Gori::Store::FTS_INDEX_MAX) + "tailofbigbody"
      cases = [
        {req_with_body("/text", nil), "jsontexttoken here", "application/json", nil},
        {req_with_body("/img", nil), "pngbytestoken", "image/png", nil},
        {req_with_body("/gz", nil), "gzipbodytoken", "text/html", "gzip"},
        {req_with_body("/chunked", nil), "5\r\nchunk\r\n5\r\ntoken\r\n0\r\n\r\n", "text/html", nil},
        {req_with_body("/big", nil), big, "text/plain", nil},
        {req_with_body("/empty", nil), "", "text/html", nil},
        {req_with_body("/nobody", nil), nil, "text/html", nil},
        {req_with_body("/post", "posttexttoken", "POST", "application/json"), "okbody", "application/json", nil},
        {req_with_body("/upload", "uploadbintoken", "POST", "application/octet-stream"), "okbody", "text/plain", nil},
        {req_with_body("/pending", "pendingreqtoken", "POST"), nil, nil, nil}, # no response at all
      ]
      cases.each do |(req, body, ct, ce)|
        id = store.insert_flow(req)
        next unless ct
        head = String.build do |io|
          io << "HTTP/1.1 200 OK\r\ncontent-type: " << ct << "\r\n"
          io << "content-encoding: " << ce << "\r\n" if ce
          io << "transfer-encoding: chunked\r\n" if body.try(&.ends_with?("0\r\n\r\n"))
          io << "\r\n"
        end
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: head.to_slice, body: body.try(&.to_slice), content_type: ct, content_encoding: ce))
      end
      store.flush
      store.fts_backlog.should eq(0)

      store.@db.using_connection do |c|
        c.exec("CREATE VIRTUAL TABLE temp.expect_fts USING fts5(req, resp, content='', contentless_delete=1, tokenize='trigram')")
        expected = [] of {Int64, String, String}
        c.query("SELECT id, request_head, substr(request_body, 1, ?), response_head, substr(response_body, 1, ?), " \
                "content_type FROM flows ORDER BY id", Gori::Store::FTS_INDEX_MAX, Gori::Store::FTS_INDEX_MAX) do |rs|
          rs.each do
            id, req_head, req_body = rs.read(Int64), rs.read(Bytes), rs.read(Bytes?)
            resp_head, resp_body, resp_ct = rs.read(Bytes?), rs.read(Bytes?), rs.read(String?)
            expected << {id, Gori::Store.body_fts_text(req_head, req_body),
                         resp_head.nil? ? "" : Gori::Store.body_fts_text(resp_head, resp_body, resp_ct)}
          end
        end
        expected.size.should eq(cases.size)
        expected.each { |(id, req, resp)| c.exec("INSERT INTO temp.expect_fts(rowid, req, resp) VALUES (?, ?, ?)", id, req, resp) }
        c.exec("CREATE VIRTUAL TABLE temp.got_vocab USING fts5vocab(main, flows_fts, instance)")
        c.exec("CREATE VIRTUAL TABLE temp.want_vocab USING fts5vocab(temp, expect_fts, instance)")
        instances = ->(t : String) {
          c.query_all("SELECT term, doc, col, offset FROM temp.#{t} ORDER BY doc, col, offset, term",
            as: {String, Int64, String, Int64})
        }
        got = instances.call("got_vocab")
        got.should eq(instances.call("want_vocab"))
        got.map(&.[0]).should contain("jso")     # the text body really was indexed...
        got.map(&.[0]).should_not contain("png") # ...and the skipped ones really were not
        got.map(&.[0]).should_not contain("gzi")
        c.exec("DROP TABLE temp.got_vocab")
        c.exec("DROP TABLE temp.want_vocab")
        c.exec("DROP TABLE temp.expect_fts")
      end
    end
  end
end
