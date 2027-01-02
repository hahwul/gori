require "../spec_helper"

# `Fuzz::HistoryRecord` — the opt-in `--record-history` write that turns a fuzz result into a
# History flow (#749). The projection mirrors MCP's own recorder; this pins the shared engine
# half plus the `records?` policy.
private def result_with(request : String?, resp_head : String, *, matched : Bool) : Gori::Fuzz::Result
  Gori::Fuzz::Result.new(
    index: 0_i64, payloads: ["p"], position: nil, status: 200, length: 2_i64, words: 1, lines: 1,
    duration_us: 10_i64, error: nil, matched: matched, incomplete: false, retried: false,
    extracted: nil, head: resp_head.to_slice, body: "ok".to_slice,
    request: request.try(&.to_slice))
end

describe Gori::Fuzz::HistoryRecord do
  describe ".records?" do
    it ":none records nothing, :all records every result, :matched records only matches" do
      m = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
      u = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 404 NF\r\n\r\n", matched: false)
      Gori::Fuzz::HistoryRecord.records?(:none, m).should be_false
      Gori::Fuzz::HistoryRecord.records?(:all, u).should be_true
      Gori::Fuzz::HistoryRecord.records?(:matched, m).should be_true
      Gori::Fuzz::HistoryRecord.records?(:matched, u).should be_false
    end
  end

  describe ".record" do
    it "says on the flow that a followed redirect answered it" do
      with_store do |store|
        r = result_with("GET /hit HTTP/1.1\r\nHost: t.test\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        notes = {0, 1, 3}.map do |hops|
          r.redirects = hops
          id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test", port: 443, http2: false,
            source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
          store.get_flow(id).not_nil!.row.advisory
        end
        notes[0].should be_nil
        notes[1].should eq("the response is from the last of 1 redirect gori followed, not from this request")
        notes[2].to_s.should contain("last of 3 redirects")
      end
    end

    # A payload that made the target sleep was filed when its answer came, after the requests
    # that had gone out behind it.
    it "files the flow at the moment the request went out" do
      r = result_with("GET /hit HTTP/1.1\r\nHost: t.test\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
      r.sent_at_us = 1_700_000_000_123_456_i64
      pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "https", host: "t.test", port: 443, http2: false,
        source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
      pair[0].created_at.should be_close(1_700_000_000_123_000_i64, 1000)
    end

    it "writes the rendered request + response as one flow" do
      with_store do |store|
        r = result_with("GET /hit?q=1 HTTP/1.1\r\nHost: t.test\r\n\r\n",
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", matched: true)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test", port: 443, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        detail = store.get_flow(id).not_nil!
        detail.row.method.should eq("GET")
        detail.row.target.should eq("/hit?q=1")
        detail.row.host.should eq("t.test")
        detail.row.status.should eq(200)
        detail.row.source.should eq(Gori::FlowSource::Kind::Fuzzer)
        detail.row.source_surface.should eq(Gori::FlowSource::Surface::Cli)
      end
    end

    # `source` is a PARAMETER, not a hardcoded `Fuzzer`. `Fuzz::Sender` is not the Fuzzer's
    # sender — the Miner, the Sequencer, Authorize, Minimize and Probe's active rules all sweep
    # through it — so the first of those to learn recording would otherwise file its flows under
    # a tool that did not send them.
    it "stamps the source it was given, not the module it lives in" do
      with_store do |store|
        r = result_with("GET /x HTTP/1.1\r\nHost: t.test\r\n\r\n",
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", matched: true)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test",
          port: 443, http2: false,
          source: Gori::FlowSource::Kind::Miner, surface: Gori::FlowSource::Surface::Mcp,
          source_ref: "job-7") { }.not_nil!
        row = store.flow_row(id).not_nil!
        row.source.should eq(Gori::FlowSource::Kind::Miner)
        row.source_surface.should eq(Gori::FlowSource::Surface::Mcp)
        row.source_ref.should eq("job-7")
      end
    end

    # The row and the flow answer two different questions. `request` is the rendered TEMPLATE
    # (what the row prints, and what "send to Repeater" seeds a tab from — a slot's overlay
    # baked into a seed would pin an identity the operator sets per send); `wire` is what
    # `Fuzz::Sender` actually wrote, after the `$NAME` pass and the active slot's overlay. The
    # recorder writes the WIRE: a sweep run as a slot was writing up to 5000 flows missing the
    # header that produced the responses stored beside them.
    it "records the WIRE bytes when the send seam rewrote the template" do
      with_store do |store|
        r = Gori::Fuzz::Result.new(
          index: 0_i64, payloads: ["p"], position: nil, status: 200, length: 2_i64, words: 1,
          lines: 1, duration_us: 10_i64, error: nil, matched: true, incomplete: false,
          retried: false, extracted: nil,
          head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, body: "ok".to_slice,
          request: "GET /hit HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice,
          wire: "GET /hit HTTP/1.1\r\nHost: t.test\r\nAuthorization: Bearer ADMIN\r\n\r\n".to_slice)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test",
          port: 443, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        String.new(store.get_flow(id).not_nil!.request_head)
          .should contain("Authorization: Bearer ADMIN")
      end
    end

    # #1423: the same row the proxy writes for these bytes, not `target = ""` and a version of
    # `/echo?x=1`.
    it "files an unframable request line as the verbatim line with no version" do
      with_store do |store|
        r = result_with("GET  /echo?x=1   HTTP/1.1\r\nHost: t.test\r\n\r\n",
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", matched: true)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "http", host: "t.test", port: 80,
          http2: false, source: Gori::FlowSource::Kind::Fuzzer,
          surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        detail = store.get_flow(id).not_nil!
        detail.row.method.should eq("GET")
        detail.row.target.should eq("GET  /echo?x=1   HTTP/1.1")
        detail.http_version.should eq("")
      end
    end

    # Over h2 the wire carried `:path: /a b`, not an h1 line, so that is what the row files.
    it "files an h2 send's target as the :path it went out with" do
      with_store do |store|
        r = result_with("POST /a b HTTP/1.1\r\nHost: t.test\r\n\r\n",
          "HTTP/2 200\r\ncontent-length: 2\r\n\r\n", matched: true)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test", port: 443,
          http2: true, source: Gori::FlowSource::Kind::Fuzzer,
          surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        detail = store.get_flow(id).not_nil!
        detail.row.target.should eq("/a b")
        detail.http_version.should eq("HTTP/2")
      end
    end

    it "keeps the attempt's duration on an error flow" do
      with_store do |store|
        r = Gori::Fuzz::Result.new(
          index: 0_i64, payloads: ["p"], position: nil, status: nil, length: 0_i64, words: 0, lines: 0,
          duration_us: 777_i64, error: "connection refused", matched: true, incomplete: false, retried: false,
          extracted: nil, head: nil, body: nil, request: "GET /x HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        row = store.flow_row(id).not_nil!
        row.state.error?.should be_true
        row.duration_us.should eq(777_i64)
      end
    end

    # The Repeater recorder files the same Result as Error (its spec: "a cut-short body as
    # Error"); a bound gori chose to stop at stays Complete (#1631).
    it "records a cut-short body as Error and a bounded stream as Complete" do
      with_store do |store|
        {nil => true, "events" => false}.each do |bounded, errored|
          r = Gori::Fuzz::Result.new(
            index: 0_i64, payloads: ["p"], position: nil, status: 200, length: 2_i64, words: 1, lines: 1,
            duration_us: 1_i64, error: nil, matched: true, incomplete: true, retried: false,
            extracted: nil, head: "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n".to_slice,
            body: "ok".to_slice, request: "GET /x HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice, bounded: bounded)
          id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "http", host: "t.test", port: 80, http2: false,
            source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
          store.flow_row(id).not_nil!.state.error?.should eq(errored)
        end
      end
    end

    it "records an h2 text send as the fields H2Engine encoded" do
      with_store do |store|
        r = result_with("GET /a HTTP/1.1\r\nX-Up: 1\r\n\r\n", "HTTP/2 200\r\n\r\n", matched: true)
        id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test", port: 443,
          http2: true, source: Gori::FlowSource::Kind::Fuzzer,
          surface: Gori::FlowSource::Surface::Cli) { }.not_nil!
        String.new(store.get_flow(id).not_nil!.request_head)
          .should eq("GET /a HTTP/2\r\nHost: t.test\r\nx-up: 1\r\n\r\n")
      end
    end

    it "files a verbatim h2 or h3 send with the field names it went out with" do
      with_store do |store|
        r = result_with("GET /a HTTP/1.1\r\nX-Up: 1\r\n\r\n", "HTTP/2 200\r\n\r\n", matched: true)
        {false, true}.each do |h3|
          id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "https", host: "t.test", port: 443,
            http2: !h3, http3: h3, source: Gori::FlowSource::Kind::Fuzzer,
            surface: Gori::FlowSource::Surface::Cli, preserve_field_case: true) { }.not_nil!
          String.new(store.get_flow(id).not_nil!.request_head).should contain("\r\nX-Up: 1\r\n")
        end
      end
    end

    it "returns nil when the result kept no request bytes (keep_bodies was :none)" do
      with_store do |store|
        r = result_with(nil, "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        Gori::Fuzz::HistoryRecord.record(store, r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { }.should be_nil
      end
    end

    # A write that raises must REPORT, not vanish: a silent rescue printed "recorded 0 flows"
    # for a run whose every insert hit a closed/locked DB, with no reason anywhere.
    it "hands a failing write to the on_error block instead of swallowing it" do
      path = File.tempname("gori-fuzzhist-closed", ".db")
      store = Gori::Store.open(path)
      store.close # every write from here raises
      seen = [] of Exception
      r = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
      id = Gori::Fuzz::HistoryRecord.record(store, r, scheme: "http", host: "t.test", port: 80, http2: false,
        source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli) { |ex| seen << ex }
      id.should be_nil
      seen.size.should eq(1) # the caller gets the reason, once
    ensure
      File.delete?(path.not_nil!)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  # The chunked write both surfaces record through: one writer transaction per chunk instead of
  # two blocking commits per row, which capped a recording sweep at ~1.1k rps.
  describe "Batch" do
    it "commits the queued rows in one write and hands each payload its own flow id, in order" do
      with_store do |store|
        errors = [] of Exception
        batch = Gori::Fuzz::HistoryRecord::Batch(Int32).new(store, ->(ex : Exception) { errors << ex; nil })
        3.times do |i|
          r = result_with("GET /r#{i} HTTP/1.1\r\nHost: t.test\r\n\r\n",
            "HTTP/1.1 20#{i} OK\r\nContent-Length: 2\r\n\r\n", matched: true)
          batch.add(Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
            source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!, i)
        end
        batch.size.should eq(3)
        seen = [] of {Int32, Int64?}
        batch.flush { |i, fid| seen << {i, fid} }
        batch.size.should eq(0)
        errors.should be_empty
        seen.map(&.[0]).should eq([0, 1, 2])
        seen.each do |(i, fid)|
          row = store.flow_row(fid.not_nil!).not_nil!
          row.target.should eq("/r#{i}")
          row.status.should eq(200 + i)
          row.state.complete?.should be_true
        end
      end
    end

    it "is due at SIZE rows and not before" do
      with_store do |store|
        batch = Gori::Fuzz::HistoryRecord::Batch(Nil).new(store, ->(_ex : Exception) { nil })
        batch.due?.should be_false
        r = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
        (Gori::Fuzz::HistoryRecord::Batch::SIZE - 1).times { batch.add(pair, nil) }
        batch.due?.should be_false
        batch.add(pair, nil)
        batch.due?.should be_true
      end
    end

    # `--record-history` printed an unrecorded row at once and the recorded rows before it
    # only when their chunk committed, so the CLI stream left arrival order.
    it "yields an unrecorded row in add order, with no id" do
      with_store do |store|
        batch = Gori::Fuzz::HistoryRecord::Batch(Int32).new(store, ->(_ex : Exception) { nil })
        r = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
        batch.add(pair, 1)
        batch.add_unrecorded(2)
        batch.add(pair, 3)
        batch.size.should eq(2)
        seen = [] of {Int32, Bool}
        batch.flush { |i, fid| seen << {i, !fid.nil?} }
        seen.should eq([{1, true}, {2, false}, {3, true}])
      end
    end

    # 256 rows of 8 MiB bodies held 2 GiB before the chunk was due.
    it "is due once the queued bodies pass MAX_BYTES" do
      with_store do |store|
        batch = Gori::Fuzz::HistoryRecord::Batch(Nil).new(store, ->(_ex : Exception) { nil })
        big = "x" * (8 * 1024 * 1024)
        r = result_with("POST / HTTP/1.1\r\n\r\n#{big}", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
        3.times { batch.add(pair, nil) }
        batch.due?.should be_false
        batch.add(pair, nil)
        batch.due?.should be_true
      end
    end

    # A row waited for the NEXT event to be checked, however long that took.
    it "answers the wait until due when idle, and flushes once due" do
      with_store do |store|
        batch = Gori::Fuzz::HistoryRecord::Batch(Nil).new(store, ->(_ex : Exception) { nil })
        flushed = 0
        batch.idle { flushed += 1 }.should be_nil
        r = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
        pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
        batch.add(pair, nil)
        wait = batch.idle { flushed += 1 }.not_nil!
        (wait > Time::Span.zero && wait <= Gori::Fuzz::HistoryRecord::Batch::MAX_AGE).should be_true
        flushed.should eq(0)
        sleep Gori::Fuzz::HistoryRecord::Batch::MAX_AGE
        batch.idle { flushed += 1 }.should be_nil
        flushed.should eq(1)
      end
    end

    it "reports a chunk that did not commit once and finishes its rows with no id" do
      path = File.tempname("gori-fuzzhist-batch-closed", ".db")
      store = Gori::Store.open(path)
      store.close
      errors = [] of Exception
      batch = Gori::Fuzz::HistoryRecord::Batch(Int32).new(store, ->(ex : Exception) { errors << ex; nil })
      r = result_with("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", matched: true)
      pair = Gori::Fuzz::HistoryRecord.pair(r, scheme: "http", host: "t.test", port: 80, http2: false,
        source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli).not_nil!
      batch.add(pair, 1)
      batch.add(pair, 2)
      seen = [] of {Int32, Int64?}
      batch.flush { |i, fid| seen << {i, fid} }
      seen.should eq([{1, nil}, {2, nil}])
      errors.size.should eq(1)
    ensure
      File.delete?(path.not_nil!)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end
