require "../support/store"

private def seed_count_flow(store : Gori::Store, host : String, status : Int32) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1",
    head: "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} X\r\n\r\n".to_slice))
  id
end

private def seed_ranked_flow(store : Gori::Store, host : String, dur_us : Int64?, size : Int32, ttfb_us : Int64? = nil) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1",
    head: "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  return id unless dur_us # no response yet
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: Bytes.new(size),
    body_size: size.to_i64, ttfb_us: ttfb_us, duration_us: dur_us))
  id
end

describe Gori::Store do
  it "keeps requested History order, late fields and a deleted row across batches" do
    with_store do |store|
      first = seed_ranked_flow(store, "first.test", 20_i64, 10, 7_i64)
      gone = seed_count_flow(store, "gone.test", 200)
      last = seed_count_flow(store, "last.test", 204)
      store.@db.exec("UPDATE flows SET state = ?, error = ? WHERE id = ?",
        Gori::Store::FlowState::Aborted.value, "cancelled", last)
      rows = store.recent_flows(3).index_by(&.id)
      store.delete_flow(gone).should be_true
      input = [rows[last], rows[gone]] + Array.new(63, rows[first]) + [rows[last]]
      expected = store.with_late_columns(input)
      heads = {first => store.request_head(first), last => store.request_head(last)}
      seen = 0
      store.each_history_row(input) do |row, head, index|
        index.should eq(seen)
        row.should eq(expected[index])
        head.should eq(heads[row.id]?)
        seen += 1
      end
      seen.should eq(input.size)
      expected.first.error.should eq("cancelled")
      expected[2].ttfb_us.should eq(7)
    end
  end

  # #1680: a row feed says why a flow failed without a `show` per errored flow — filled by
  # `with_late_columns`, never by `SELECT_ROW` (the list index does not carry `error`).
  it "fills an errored flow's stored error on its row, and nil on any other" do
    with_store do |store|
      ok = seed_count_flow(store, "a.test", 200)
      failed = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "b.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: b.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: failed, status: 0, head: Bytes.empty, state: Gori::Store::FlowState::Error, error: "upstream connect failed: b.test:443"))
      rows = store.recent_flows(10)
      rows.find! { |r| r.id == failed }.error.should be_nil # the list read leaves it alone
      filled = store.with_late_columns(rows)
      filled.map(&.id).should eq(rows.map(&.id))
      filled.find! { |r| r.id == failed }.error.should eq("upstream connect failed: b.test:443")
      filled.find! { |r| r.id == ok }.error.should be_nil
      store.get_flow(failed).not_nil!.row.error.should eq("upstream connect failed: b.test:443")
    end
  end

  it "caps each side's body on its own, and tells an unread body from a missing one" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
        method: "POST", target: "/", http_version: "HTTP/1.1", head: "POST / HTTP/1.1\r\n\r\n".to_slice,
        body: "request".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: "response".to_slice))
      bodies = ->(d : Gori::Store::FlowDetail?) { {d.not_nil!.request_body, d.not_nil!.response_body} }
      bodies.call(store.get_flow(id)).should eq({"request".to_slice, "response".to_slice})
      bodies.call(store.get_flow(id, body_max: 3)).should eq({"req".to_slice, "res".to_slice})
      bodies.call(store.get_flow(id, body_max: 3, response_body_max: 0)).should eq({"req".to_slice, Bytes.empty})
      bodies.call(store.get_flow(id, body_max: 0, response_body_max: 4)).should eq({Bytes.empty, "resp".to_slice})
      bare = seed_count_flow(store, "b.test", 204)
      bodies.call(store.get_flow(bare, body_max: 0)).should eq({nil, nil})
    end
  end

  # #1648: `count_matching` is `search` without the rows, so the number an agent or a script
  # asks for and the pages it would otherwise walk can never disagree.
  describe "#count_matching" do
    it "counts what search would return, past any page size, and every flow for EMPTY" do
      with_store do |store|
        7.times { seed_count_flow(store, "a.test", 500) }
        3.times { seed_count_flow(store, "b.test", 200) }
        filter = Gori::QL.parse("status:500")
        store.count_matching(filter).should eq(7)
        store.count_matching(filter).should eq(store.search(filter, 100).size)
        store.count_matching(Gori::QL.parse("host:nowhere.test")).should eq(0)
        store.count_matching(Gori::QL::EMPTY).should eq(10)
      end
    end

    it "raises on a query SQLite refuses to run instead of answering 0" do
      with_store do |store|
        seed_count_flow(store, "a.test", 200)
        broken = Gori::QL::Filter.new("no_such_column = 1", [] of DB::Any)
        expect_raises(Exception) { store.count_matching(broken) }
      end
    end
  end

  # The scan's id list: what `search` matches, oldest first, without materialising a row.
  describe "#flow_ids" do
    it "lists every matching id oldest first, and every flow for nil" do
      with_store do |store|
        ids = [seed_count_flow(store, "a.test", 200), seed_count_flow(store, "b.test", 500), seed_count_flow(store, "a.test", 500)]
        store.flow_ids(nil).should eq(ids)
        filter = Gori::QL.parse("host:a.test")
        store.flow_ids(filter).should eq(store.search(filter, 10).map(&.id).reverse!)
        store.flow_ids(filter).should eq([ids[0], ids[2]])
      end
    end
  end

  describe "#ranked" do
    # The order is re-derived over the rows read back, so it has to be SQLite's own.
    it "orders as the column does, NULL last and ties newest first" do
      with_store do |store|
        r = Random.new(2356)
        60.times do
          dur = r.rand(4) == 0 ? nil : r.rand(5).to_i64
          seed_ranked_flow(store, "a.test", dur, r.rand(4), dur.try { |d| 4_i64 - d })
        end
        Gori::Store::Rank.values.each do |by|
          expected = store.@db.query_all("SELECT id FROM flows ORDER BY #{by.column} DESC, id DESC", as: Int64)
          {1, 25, 60, 200}.each do |limit|
            store.ranked(nil, by, limit).map(&.id).should eq(expected.first(limit)), "#{by} #{limit}"
          end
        end
        store.ranked(nil, Gori::Store::Rank::Ttfb, 1).first.ttfb_us.should eq(4_i64)
      end
    end

    it "returns the top flows by duration or total size, ties newest first, unanswered last by duration" do
      with_store do |store|
        fast = seed_ranked_flow(store, "a.test", 5_000_i64, 900, 4_000_i64)
        slow = seed_ranked_flow(store, "a.test", 90_000_i64, 10, 10_000_i64)
        tie = seed_ranked_flow(store, "b.test", 90_000_i64, 20, 50_000_i64)
        pending = seed_ranked_flow(store, "a.test", nil, 0)
        store.ranked(nil, Gori::Store::Rank::Slowest, 10).map(&.id).should eq([tie, slow, fast, pending])
        store.ranked(nil, Gori::Store::Rank::Slowest, 1).map(&.id).should eq([tie])
        store.ranked(nil, Gori::Store::Rank::Largest, 1).map(&.id).should eq([fast])
        store.ranked(nil, Gori::Store::Rank::Ttfb, 4).map(&.id).should eq([tie, slow, fast, pending])
        filter = Gori::QL.parse("host:a.test")
        store.ranked(filter, Gori::Store::Rank::Slowest, 2).map(&.id).should eq([slow, fast])
      end
    end

    # "largest" means what `size:` and the printed `size` mean: request + response bytes. An
    # upload with a tiny answer outranks a bigger answer to a GET, and a pending flow ranks
    # by the request bytes it has.
    it "ranks largest by the total size it prints, not the response alone" do
      with_store do |store|
        get = seed_ranked_flow(store, "a.test", 1_000_i64, 900)
        upload = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
          method: "POST", target: "/up", http_version: "HTTP/1.1",
          head: "POST /up HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice, body: Bytes.new(5_000),
          body_size: 5_000_i64, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: upload, status: 201, head: "HTTP/1.1 201 Created\r\n\r\n".to_slice,
          body: Bytes.new(0), body_size: 0_i64, duration_us: 1_000_i64))
        pending = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
          method: "POST", target: "/slow", http_version: "HTTP/1.1",
          head: "POST /slow HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice, body: Bytes.new(2_000),
          body_size: 2_000_i64, source: Gori::FlowSource::Kind::Proxy))
        rows = store.ranked(nil, Gori::Store::Rank::Largest, 10)
        rows.map(&.id).should eq([upload, pending, get])
        rows.map(&.size).should eq(rows.map(&.size).sort!.reverse!)
      end
    end
  end
end

# What an open over the retention cap says (the sweep removes the excess later, a chunk at a time).
describe Gori::Store, "#flows_over_retention" do
  it "counts the flows past the cap this store was opened with, 0 under it or with no cap" do
    path = File.tempname("gori-spec", ".db")
    begin
      seed = Gori::Store.open(path, retention_flows: Gori::Store::RETENTION_UNLIMITED)
      5.times { |i| seed_count_flow(seed, "h#{i}.test", 200) }
      seed.flows_over_retention.should eq(0) # unlimited: nothing to say
      seed.close
      {3 => 2_i64, 5 => 0_i64, 10 => 0_i64}.each do |cap, over|
        store = Gori::Store.open(path, retention_flows: cap)
        store.flows_over_retention.should eq(over)
        store.count.should eq(5) # opening deletes nothing
        store.close
      end
    ensure
      delete_db_files(path)
    end
  end
end

describe Gori::Store do
  it "preserves duplicates, order and missing rows on both sides of a late-column batch" do
    with_store do |store|
      a = seed_ranked_flow(store, "a.test", 3_i64, 1, 2_i64)
      b = seed_ranked_flow(store, "b.test", 9_i64, 1, 7_i64)
      rows = store.recent_flows(2)
      input = Array.new(1001) { |i| rows[i % 2] }
      late = store.with_late_columns(input)
      late.map(&.id).should eq(input.map(&.id))
      late.map(&.ttfb_us).should eq(input.map { |row| row.id == a ? 2_i64 : 7_i64 })
      store.with_late_columns([] of Gori::Store::FlowRow).should be_empty
      store.flow_states([a, b, b, -1_i64]).keys.sort!.should eq([a, b])
      store.flow_states([] of Int64).should be_empty
    end
  end
end

describe "History field projection" do
  it "reads only requested fields across the bind limit and skips missing ids" do
    with_store do |store|
      store.flows_empty?.should be_true
      first = seed_ranked_flow(store, "first.test", 20_i64, 1024, 7_i64)
      last = seed_ranked_flow(store, "last.test", nil, 0)
      store.flows_empty?.should be_false
      flags = Gori::Store::HistoryField::RequestHead | Gori::Store::HistoryField::Ttfb
      ids = [last] + Array.new(65) { |i| (1000 + i).to_i64 } + [first]
      fields = {} of Int64 => Gori::Store::HistoryFields
      store.each_history_fields(ids, flags) { |data| fields[data.id] = data }
      fields.keys.sort!.should eq([first, last])
      fields[first].request_head.should eq(store.request_head(first))
      fields[first].response_head.should be_nil
      fields[first].ttfb_us.should eq(7)
      fields[last].ttfb_us.should be_nil
      fields[last].status.should be_nil
      fields[last].state.pending?.should be_true
      response = store.get_flow(first).not_nil!.response_head
      store.each_history_fields([first], Gori::Store::HistoryField::ResponseHead) do |data|
        data.request_head.should be_nil
        data.response_head.should eq(response)
        data.ttfb_us.should be_nil
      end
      store.each_history_fields([] of Int64, flags) { fail "empty batch" }
    end
  end
end

describe "History detail metadata" do
  it "checks the actual logs independently of the response status" do
    with_store do |store|
      hinted = seed_ranked_flow(store, "hints.test", nil, 0)
      other = seed_count_flow(store, "plain.test", 200)
      interims = Gori::Store::Interims.new
      interims.add(103, "HTTP/1.1 103 Early Hints\r\n\r\n".to_slice)
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: hinted, status: 200,
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, interims: interims))
      store.history_detail_info(hinted).should eq(Gori::Store::HistoryDetailInfo.new(0, true, false))
      store.insert_ws_message(other, "in", 1, "hello".to_slice)
      store.history_detail_info(other).should eq(Gori::Store::HistoryDetailInfo.new(0, false, true))
      store.history_detail_info(hinted).messages.should be_false
    end
  end
end
