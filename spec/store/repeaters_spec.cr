require "../spec_helper"

private def with_store(&)
  path = File.tempname("gori-repeaters", ".db")
  store = Gori::Store.open(path)
  begin
    yield store, path
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

describe "Gori::Store repeater tabs (v9)" do
  it "replaces the incomplete flag together with the stored body" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.get_repeater_full(id).not_nil!.response_incomplete.should be_nil
      head = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n".to_slice
      [true, false].each do |cut|
        body = (cut ? "hel" : "hello").to_slice
        store.update_repeater_response(id, head, body, nil, 9_i64, request_sha256: nil, incomplete: cut).should be_true
        row = store.get_repeater_full(id).not_nil!
        row.response_body.should eq(body)
        row.response_incomplete.should eq(cut)
        store.repeaters_meta.first.response_incomplete.should eq(cut)
      end
    end
  end

  it "distinguishes a missing tab, an unanswered tab and a stored answer" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.repeater_response_parts(id + 1).should be_nil
      store.repeater_response_parts(id).should eq({nil, nil})
      head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
      body = Bytes[0, 0xff, 0x41]
      store.update_repeater_response(id, head, body, nil, 1_i64, request_sha256: nil)
      store.repeater_response_parts(id).should eq({head, body})
    end
  end

  it "round-trips insert → load" do
    with_store do |store|
      store.repeaters.should be_empty
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, 7_i64, 0)
      id.should be > 0

      rows = store.repeaters
      rows.size.should eq(1)
      r = rows.first
      r.id.should eq(id)
      r.target.should eq("https://a.test")
      r.request.should eq("GET / HTTP/1.1\r\n\r\n".to_slice)
      r.http2?.should be_false
      r.auto_content_length?.should be_true
      r.flow_id.should eq(7_i64)
      r.position.should eq(0)
    end
  end

  it "round-trips the http2 + auto_content_length flags and a NULL flow_id" do
    with_store do |store|
      id = store.insert_repeater("http://h2.test", "POST / HTTP/2\r\n\r\n".to_slice, true, false, nil, 0)
      r = store.repeaters.find!(&.id.==(id))
      r.http2?.should be_true
      r.auto_content_length?.should be_false
      r.flow_id.should be_nil
    end
  end

  it "updates a tab in place" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater(id, "https://b.test", "PUT /x HTTP/1.1\r\n\r\n".to_slice, true, false)
      r = store.repeaters.find!(&.id.==(id))
      r.target.should eq("https://b.test")
      r.request.should eq("PUT /x HTTP/1.1\r\n\r\n".to_slice)
      r.http2?.should be_true
      r.auto_content_length?.should be_false
    end
  end

  it "deletes a tab" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.delete_repeater(id)
      store.repeaters.should be_empty
    end
  end

  it "orders by position then id (id breaks a position tie)" do
    with_store do |store|
      a = store.insert_repeater("https://a.test", "a".to_slice, false, true, nil, 2)
      b = store.insert_repeater("https://b.test", "b".to_slice, false, true, nil, 0)
      c = store.insert_repeater("https://c.test", "c".to_slice, false, true, nil, 0) # tie with b → id breaks it
      store.repeaters.map(&.id).should eq([b, c, a])
    end
  end

  it "renumbers the workbench densely in the given order" do
    with_store do |store|
      a = store.insert_repeater("https://a.test", "a".to_slice, false, true, nil, 0)
      b = store.insert_repeater("https://b.test", "b".to_slice, false, true, nil, 1)
      c = store.insert_repeater("https://c.test", "c".to_slice, false, true, nil, 2)

      store.set_repeater_positions([c, a, b]).should be_true
      store.repeaters.map(&.id).should eq([c, a, b])
      store.repeaters.map(&.position).should eq([0, 1, 2])
    end
  end

  it "repairs a sparse, COLLIDING position space (the shape a close used to leave)" do
    with_store do |store|
      # Positions {0, 5, 5}: what the workbench looked like after closes, because
      # `insert_repeater`'s callers passed the row COUNT and nothing renumbered.
      a = store.insert_repeater("https://a.test", "a".to_slice, false, true, nil, 0)
      b = store.insert_repeater("https://b.test", "b".to_slice, false, true, nil, 5)
      c = store.insert_repeater("https://c.test", "c".to_slice, false, true, nil, 5)

      store.set_repeater_positions(store.repeaters.map(&.id))
      store.repeaters.map(&.position).should eq([0, 1, 2])
      store.repeaters.map(&.id).should eq([a, b, c])
    end
  end

  it "appends past the HIGHEST position in use, not the row count" do
    with_store do |store|
      # A sparse space is exactly where `repeaters_meta.size` put a new tab in the MIDDLE.
      store.insert_repeater("https://a.test", "a".to_slice, false, true, nil, 0)
      store.insert_repeater("https://b.test", "b".to_slice, false, true, nil, 9)
      store.next_repeater_position.should eq(10)

      last = store.insert_repeater("https://c.test", "c".to_slice, false, true, nil,
        store.next_repeater_position)
      store.repeaters.last.id.should eq(last)
    end
  end

  it "starts from 0 on an empty workbench" do
    with_store { |store| store.next_repeater_position.should eq(0) }
  end

  it "saturates instead of Int32-overflowing when a row holds Int32::MAX" do
    with_store do |store|
      # MCP `create_repeater` accepts the whole Int32 range, so a poisoned `position` of
      # Int32::MAX can be stored. `MAX(position) + 1` then overflowed `.to_i32` and crashed the
      # very next "new tab" on every surface (the TUI's has no rescue). Saturating parks the
      # new row at the end rather than raising.
      store.insert_repeater("https://a.test", "a".to_slice, false, true, nil, Int32::MAX)
      store.next_repeater_position.should eq(Int32::MAX)
    end
  end

  it "starts a fresh tab with no persisted response (V11 columns NULL)" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      r = store.repeaters.find!(&.id.==(id))
      r.response_head.should be_nil
      r.response_body.should be_nil
      r.response_error.should be_nil
      r.response_duration_us.should be_nil
    end
  end

  it "round-trips a persisted last response (head + body + duration)" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice
      body = "PONG".to_slice
      store.update_repeater_response(id, head, body, nil, 4200_i64, request_sha256: nil)
      r = store.repeaters.find!(&.id.==(id))
      String.new(r.response_head.not_nil!).should eq("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n")
      String.new(r.response_body.not_nil!).should eq("PONG")
      r.response_error.should be_nil
      r.response_duration_us.should eq(4200_i64)
      # the request side is untouched by a response write
      r.request.should eq("GET / HTTP/1.1\r\n\r\n".to_slice)
    end
  end

  it "stores the digest of the request that produced the response, and answers NULL for one \
      persisted without it" do
    with_store do |store|
      req = "GET /admin HTTP/1.1\r\nHost: a.test\r\n\r\n"
      id = store.insert_repeater("https://a.test", req.to_slice, false, true, nil, 0)
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "ok".to_slice, nil, 1_i64,
        request_sha256: Gori::Evidence.request_digest(req.to_slice))
      store.get_repeater_full(id).not_nil!.response_request_sha256
        .should eq(Gori::Evidence.request_digest(req.to_slice))
      # The full project-open read carries it too — the freeze path is not the only reader.
      store.repeaters.find!(&.id.==(id)).response_request_sha256.should_not be_nil

      # A later response write REPLACES the digest with its own request's; the column belongs
      # to the response beside it, not to the row's history.
      store.update_repeater(id, "https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil)
      store.update_repeater_response(id, "HTTP/1.1 204 No Content\r\n\r\n".to_slice, nil, nil, 2_i64,
        request_sha256: nil)
      store.get_repeater_full(id).not_nil!.response_request_sha256.should be_nil
    end
  end

  it "repeaters_meta omits the response BLOBs (lighter reconcile poll)" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "body".to_slice, nil, 1_i64, request_sha256: nil)
      meta = store.repeaters_meta.find!(&.id.==(id))
      meta.response_head.should be_nil # not loaded by the metadata query
      meta.response_body.should be_nil
      meta.target.should eq("https://a.test")                            # request side intact
      store.repeaters.find!(&.id.==(id)).response_head.should_not be_nil # full query still carries it
    end
  end

  it "persists an errored send (empty head, nil body, error text)" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_response(id, Bytes.empty, nil, "connect failed: a.test:443", 0_i64, request_sha256: nil)
      r = store.repeaters.find!(&.id.==(id))
      r.response_body.should be_nil
      r.response_error.should eq("connect failed: a.test:443")
    end
  end

  # `exec_task_ok` answers "did the batch COMMIT", and an UPDATE aimed at an id nobody has
  # commits having matched nothing. Every headless send closes the store, dials, and reopens
  # to write — so a `gori run repeater delete`, a TUI closing the tab or MCP `delete_repeater`
  # inside that window used to be answered "response saved" about a row that no longer existed.
  it "answers false for a response written to an id no row has" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.delete_repeater(id).should be_true
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64,
        request_sha256: nil).should be_false
      store.repeater_exists?(id).should be_false
    end
  end

  it "answers true for a response written to a live row, and says the row exists" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.repeater_exists?(id).should be_true
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64,
        request_sha256: nil).should be_true
    end
  end

  # Same window on a minimize `--apply` (CLI and MCP): the search takes seconds, then the row is
  # rewritten. A tab closed meanwhile must not be reported as applied.
  it "answers false for a request update aimed at an id no row has" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater(id, "https://a.test", "GET /min HTTP/1.1\r\n\r\n".to_slice, false, true).should be_true
      store.delete_repeater(id).should be_true
      store.update_repeater(id, "https://a.test", "GET /min HTTP/1.1\r\n\r\n".to_slice, false, true).should be_false
    end
  end

  it "answers false when a peer holds the writer slot" do
    path = File.tempname("gori-repeaters-contended", ".db")
    store = Gori::Store.open(path, busy_timeout_ms: 1)
    peer = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=1")
    begin
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      lock = peer.checkout
      begin
        lock.exec("BEGIN IMMEDIATE")
        store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64,
          request_sha256: nil).should be_false
      ensure
        lock.exec("ROLLBACK") rescue nil
        lock.release rescue nil
      end
    ensure
      peer.close rescue nil
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
      File.delete?("#{path}.open.lock")
    end
  end

  it "reads a legacy row whose `request` was bound as a Crystal String (TEXT storage " \
     "class), the way an out-of-date gori writer bound it before the V2 fix" do
    with_store do |store, path|
      # Bypass insert_repeater (always binds Bytes) to reproduce a row written by a
      # mismatched-version writer still on the pre-V2 String bind — e.g. a long-lived
      # `gori mcp`/TUI process running an out-of-date binary against an
      # already-migrated project db. SQLite stores a String bind as TEXT storage class
      # even in a column declared/affinity TEXT-or-BLOB; reading it back as Bytes used
      # to raise an unhandled DB::ColumnTypeMismatchError. The body carries an embedded
      # NUL byte — the exact historical failure mode the V2 migration's own comment
      # describes (a single-arg `String.new(ptr)` read stops at the first 0x00) — so
      # this also guards against a future regression to a String-based (not CAST'd)
      # read silently truncating instead of raising.
      raw = DB.open("sqlite3:#{path}")
      begin
        now = Time.utc.to_unix_ms.to_i64 * 1000
        raw.exec(
          "INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, position) " \
          "VALUES (?,?,?,?,?,?,?)",
          now, now, "https://legacy.test", "POST /legacy HTTP/1.1\r\nContent-Length: 3\r\n\r\nA\u0000B", 0, 1, 0)
      ensure
        raw.close
      end

      expected = "POST /legacy HTTP/1.1\r\nContent-Length: 3\r\n\r\nA\u0000B".to_slice
      expected.includes?(0_u8).should be_true # sanity: the embedded NUL survives, not stripped by the literal itself
      id = store.repeaters.first.id
      store.repeaters.find!(&.id.==(id)).request.should eq(expected)
      store.get_repeater(id).not_nil!.request.should eq(expected)
      store.get_repeater_full(id).not_nil!.request.should eq(expected)
      store.repeaters_meta.find!(&.id.==(id)).request.should eq(expected)
      store.repeaters_mcp.find!(&.id.==(id)).request.should eq(expected)
    end
  end

  it "round-trips the V31 tags column (default nil, set + clear)" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.repeaters.find!(&.id.==(id)).tags.should be_nil # untagged by default

      store.set_repeater_tags(id, "idor auth")
      store.repeaters.find!(&.id.==(id)).tags.should eq("idor auth")

      # tagging does not rewrite the request (its own narrow UPDATE, like the name)
      store.repeaters.find!(&.id.==(id)).request.should eq("GET / HTTP/1.1\r\n\r\n".to_slice)

      store.set_repeater_tags(id, nil) # blank clears the column back to NULL
      store.repeaters.find!(&.id.==(id)).tags.should be_nil
    end
  end

  # V11: the operator's override of WebSocket auto-detection (the TUI's `^V`). It has to
  # survive on EVERY read path, not just the one the TUI opens with — `repeaters_meta` is the
  # reconcile poll's source, and an override missing from it reads as a peer reverting the tab.
  it "round-trips the V11 ws_http_only override on every read path" do
    with_store do |store|
      handshake = "GET /s HTTP/1.1\r\nUpgrade: websocket\r\n\r\n".to_slice
      off = store.insert_repeater("https://ws.test", handshake, false, true, nil, 0)
      on = store.insert_repeater("https://ws.test", handshake, false, true, nil, 1,
        ws_http_only: true)

      store.repeaters.find!(&.id.==(off)).ws_http_only?.should be_false # default: auto-detect
      store.repeaters.find!(&.id.==(on)).ws_http_only?.should be_true
      store.repeaters_meta.find!(&.id.==(on)).ws_http_only?.should be_true
      store.repeaters_mcp.find!(&.id.==(on)).ws_http_only?.should be_true
      store.get_repeater(on).not_nil!.ws_http_only?.should be_true
      store.get_repeater_full(on).not_nil!.ws_http_only?.should be_true
    end
  end

  it "updates the ws_http_only override without disturbing the request" do
    with_store do |store|
      handshake = "GET /s HTTP/1.1\r\nUpgrade: websocket\r\n\r\n".to_slice
      id = store.insert_repeater("https://ws.test", handshake, false, true, nil, 0)

      store.update_repeater(id, "https://ws.test", handshake, false, true, nil,
        ws_keep_key: false, ws_http_only: true).should be_true
      r = store.repeaters.find!(&.id.==(id))
      r.ws_http_only?.should be_true
      r.request.should eq(handshake) # the override selects an engine; it rewrites nothing

      store.update_repeater(id, "https://ws.test", handshake, false, true, nil,
        ws_keep_key: false, ws_http_only: false).should be_true
      store.repeaters.find!(&.id.==(id)).ws_http_only?.should be_false # …and flips back
    end
  end
end

# A Probe finding raised by a Repeater send names its tab, and promoting the finding links the new
# issue to that id. Closing the tab must take the name with it, and (V40) the id must not come back.
describe "Gori::Store delete_repeater and a Probe finding's sample tab" do
  req = "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice

  it "clears the finding's sample tab, so a promotion links no successor" do
    with_store do |store, _|
      r1 = store.insert_repeater("https://a.test", req, false, true, nil, 0)
      store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test", "https://a.test/", "t",
        Gori::Store::Severity::Low, repeater_id: r1))
      store.probe_issues.first.sample_repeater_id.should eq(r1)
      store.delete_repeater(r1).should be_true
      store.probe_issues.first.sample_repeater_id.should be_nil

      r2 = store.insert_repeater("https://other.test", "POST /admin/delete HTTP/1.1\r\nHost: other.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      r2.should_not eq(r1) # V40: closing the newest tab no longer frees its id
      res = Gori::Probe::Triage.promote(store, store.probe_issues.first)
      res.promoted?.should be_true
      store.list_links(Gori::Store::LinkOwnerKind::Issue, res.issue_id.not_nil!).should be_empty
    end
  end

  # It runs on the writer fiber at every tab close, so it must not scan every finding.
  it "finds the tab's findings through the partial index" do
    with_store do |store, _|
      plan = store.@db.query_all("EXPLAIN QUERY PLAN UPDATE probe_issues SET sample_repeater_id = NULL " \
                                 "WHERE sample_repeater_id = ?", 1_i64, as: {Int64, Int64, Int64, String}).map(&.[3])
      plan.join(" ").should contain("idx_probe_issues_sample_repeater")
    end
  end

  it "leaves a finding sampled from another tab alone" do
    with_store do |store, _|
      keep = store.insert_repeater("https://a.test", req, false, true, nil, 0)
      gone = store.insert_repeater("https://b.test", req, false, true, nil, 1)
      store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test", "https://a.test/", "t",
        Gori::Store::Severity::Low, repeater_id: keep))
      store.delete_repeater(gone).should be_true
      store.probe_issues.first.sample_repeater_id.should eq(keep)
    end
  end
end
