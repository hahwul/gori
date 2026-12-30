require "../spec_helper"
require "../support/probe_harness"

# What the analyzer does about flows it could not finish at once: the catch-up sweep, the passive
# retry set and the flows waiting for the active worker. All of it runs on the thread the proxy
# runs on, so each of these used to be a pause in proxied traffic.
module Gori::Probe
  class Analyzer
    def backlog_event(id : Int64) : Nil
      process_passive_event(Store::FlowEvent.new(id, :updated))
    end

    def backlog_catch_up : Nil
      catch_up
    end

    def backlog_mark(id : Int64) : Nil
      mark_analyzed(id)
    end

    def backlog_sweep(cursor : Int64) : Nil
      @flow_cursor = cursor
      trim_swept(@analyzed)
    end

    def backlog_started_after=(id : Int64)
      @started_after = id
    end

    def backlog_seed : Nil
      next_catch_up_rows
    end

    def backlog_retry_active : Nil
      retry_active
    end

    def backlog_offer(detail : Store::FlowDetail) : Bool
      maybe_enqueue_active(detail)
    end

    # The next queued task, taken by a worker that never comes back with it.
    def backlog_take : ActiveTask
      host, task = @active_jobs.take.not_nil!
      @active_jobs.release(host)
      task
    end

    def backlog_run(task : ActiveTask) : Nil
      run_active(task, backlog_line)
    end

    # The worker's sender for `detail`'s origin, instead of one that dials.
    def backlog_sender(detail : Store::FlowDetail, sender : Gori::Fuzz::Sender) : Nil
      worker_sender(detail, backlog_line)
      backlog_line.sender = sender
    end

    private def backlog_line : Line
      @backlog_line ||= Line.new
    end

    # Fill `host`'s share of the queue with tasks for `id`.
    def backlog_fill(id : Int64, host = "acme.test") : Nil
      task = ActiveTask.new(id, Active::Options::DEFAULT, [] of String, {"https", host, 443})
      while @active_jobs.push(host, task)
      end
    end
  end
end

private alias Analyzer = Gori::Probe::Analyzer

private class SilentSender < Gori::Fuzz::Sender
  getter sent = 0

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new(Bytes.empty, nil, nil, Analyzer::ACTIVE_TIMEOUT.total_microseconds.to_i64,
      "Read timed out", timed_out: true)
  end
end

private HTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def analyzer(store, mode = Gori::Probe::Mode::Passive, scope = Gori::Scope.load(store)) : Analyzer
  Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), mode, true)
end

private def active_analyzer(store) : Analyzer
  scope = Gori::Scope.load(store)
  scope.add("include", "host", "acme.test")
  analyzer(store, Gori::Probe::Mode::Active, scope)
end

private def captured(i : Int32, host = "acme.test") : Gori::Store::CapturedRequest
  Gori::Store::CapturedRequest.new(created_at: 1_i64 + i, scheme: "https", host: host, port: 443,
    method: "GET", target: "/#{i}", http_version: "HTTP/1.1",
    head: "GET /#{i} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy)
end

private def answered(id = 0_i64, state = Gori::Store::FlowState::Complete) : Gori::Store::CapturedResponse
  Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: HTML.to_slice, body: "x".to_slice,
    content_type: "text/html", state: state, duration_us: 1_i64)
end

private def hits(store) : Int64
  store.probe_issues.sum(&.hit_count.to_i64)
end

describe "Probe::Analyzer catch-up sweep" do
  # One page per tick fell behind at 17 flows/s, and never came back.
  it "reaches everything captured since start in one sweep" do
    with_store do |store|
      n = Analyzer::CATCHUP_SCAN + 50
      pairs = (0...n).map { |i| {captured(i, i == 1 ? "early.test" : "acme.test"), answered.as(Gori::Store::CapturedResponse?)} }
      ids = store.insert_import_batch_ids(pairs)
      a = analyzer(store)
      a.backlog_started_after = ids.first
      a.backlog_catch_up
      a.@flow_cursor.should eq(ids.last)
      store.probe_issues.map(&.host).should contain("early.test")
      a.stop
    end
  end

  # From cursor 0 the next sweep scanned, and counted the findings of, the whole project again.
  it "stays near the newest flows when the first sweep is cut off" do
    with_store do |store|
      n = Analyzer::CATCHUP_SCAN + 50
      ids = store.insert_import_batch_ids((0...n).map { |i| {captured(i), answered.as(Gori::Store::CapturedResponse?)} })
      {nil, ids[9]}.each do |since|
        a = analyzer(store)
        since.try { |id| a.backlog_started_after = id }
        a.backlog_seed # its rows are never processed
        a.@flow_cursor.should eq(since || ids[-Analyzer::CATCHUP_SCAN] - 1)
        a.stop
      end
    end
  end

  it "keeps the backfill of an analyzer that was never started to the newest rows" do
    with_store do |store|
      n = Analyzer::CATCHUP_SCAN + 50
      ids = store.insert_import_batch_ids((0...n).map { |i| {captured(i), answered.as(Gori::Store::CapturedResponse?)} })
      a = analyzer(store)
      a.backlog_catch_up
      a.@analyzed.size.should eq(Analyzer::CATCHUP_SCAN)
      a.@analyzed.includes?(ids.first).should be_false
      a.stop
    end
  end

  # Forgetting an id the sweep has not reached made it scan the flow, and count its findings, twice.
  it "does not forget an analyzed flow the sweep has yet to pass" do
    with_store do |store|
      a = analyzer(store)
      cap = Analyzer::ANALYZED_CAP
      (1_i64..cap + 10).each { |id| a.backlog_mark(id) }
      a.@analyzed.size.should eq(cap + 10)
      a.backlog_sweep(4_i64)
      a.@analyzed.first.should eq(5_i64)
      a.backlog_sweep((cap + 10).to_i64)
      a.@analyzed.size.should eq(cap)
      a.stop
    end
  end

  # The write that ends a pass waits for the writer, and the other feed used to walk in.
  it "counts a flow once when the feed and the sweep reach it together" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, body: "x")
      alone = Gori::Probe::Passive.analyze(flow).size
      alone.should be > 0
      a = analyzer(store)
      done = Channel(Nil).new(2)
      spawn { a.backlog_event(flow.row.id); done.send(nil) }
      spawn { a.backlog_catch_up; done.send(nil) }
      2.times { done.receive }
      a.backlog_catch_up
      hits(store).should eq(alone)
      a.@retry_flows.should be_empty
      a.stop
    end
  end
end

describe "Probe::Analyzer passive retry" do
  it "waits for a pending flow and lets a failed one go" do
    with_store do |store|
      pending = store.insert_flow(captured(1, "slow.test"))
      failed = store.insert_flow(captured(2))
      store.update_response(answered(failed, Gori::Store::FlowState::Error))
      a = analyzer(store)
      [pending, failed].each { |id| a.backlog_event(id) }
      a.@retry_flows.to_a.should eq([pending])
      a.backlog_catch_up
      a.@retry_flows.to_a.should eq([pending])

      store.update_response(answered(pending))
      a.backlog_catch_up
      a.@retry_flows.should be_empty
      store.probe_issues.map(&.host).uniq!.should eq(["slow.test"])
      a.stop
    end
  end

  it "drops a flow that was deleted while it waited" do
    with_store do |store|
      id = store.insert_flow(captured(1))
      a = analyzer(store)
      a.backlog_event(id)
      store.delete_flow(id)
      a.backlog_catch_up
      a.@retry_flows.should be_empty
      a.stop
    end
  end
end

describe "Probe::Analyzer WebSocket backlog" do
  # A page is matched a slice at a time, and is still one page to the count.
  it "counts a secret repeated across one page once" do
    with_store do |store|
      id = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n").row.id
      (Analyzer::WS_SLICE * 3).times { store.insert_ws_message(id, "in", 1, "token=#{PROBE_AWS_KEY_ID}".to_slice) }
      a = analyzer(store)
      a.backlog_event(id)
      store.probe_issues.find(&.code.==("secret_in_ws")).try(&.hit_count).should eq(1)
      a.stop
    end
  end
end

describe "Probe::Analyzer active retry" do
  # The hold belongs to the address that was dialled.
  it "offers a waiting flow again once an override dials another address" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      overrides = Gori::HostOverrides.load(store)
      a = Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, true, overrides: overrides)
      flow = probe_capture_flow(store, HTML, target: "/a?q=1", body: "x")
      a.backlog_offer(flow).should be_true
      task = a.backlog_take
      origin = Gori::Probe::Active::Breaker.origin(flow.row, overrides)
      Gori::Probe::Active::Breaker::SILENT_FLOWS.times { a.@breaker.unanswered(origin) }
      a.backlog_run(task)
      a.backlog_retry_active
      a.@active_jobs.size.should eq(0)
      overrides.add("acme.test", "127.0.0.9").should be_true
      a.backlog_retry_active
      a.@active_jobs.size.should eq(1)
      a.stop
    end
  end

  # A deleted flow is only noticed by loading it, which is what these two count.
  it "loads nothing while the queue is full" do
    with_store do |store|
      a = active_analyzer(store)
      flow = probe_capture_flow(store, HTML, target: "/a?q=1", body: "x")
      a.backlog_fill(flow.row.id)
      a.@active_jobs.size.should eq(Analyzer::ACTIVE_QUEUE)
      a.backlog_offer(flow).should be_false
      store.delete_flow(flow.row.id)
      a.backlog_retry_active
      a.@active_retry.keys.should eq([flow.row.id])

      a.backlog_take
      a.backlog_retry_active
      a.@active_retry.should be_empty
      a.stop
    end
  end

  it "settles a flow from its keys once another flow's probe covered them" do
    with_store do |store|
      a = active_analyzer(store)
      first, twin = {1, 2}.map { probe_capture_flow(store, HTML, target: "/a?q=1", body: "x") }
      a.backlog_offer(first).should be_true
      a.backlog_offer(twin).should be_false
      a.@active_retry.keys.should eq([twin.row.id])
      a.backlog_retry_active # still queued for `first`
      a.@active_retry.keys.should eq([twin.row.id])
      a.@active_queued_keys.clear # `first` was probed: its keys stay seen
      a.backlog_retry_active
      a.@active_retry.should be_empty
      a.stop
    end
  end

  # The keys of a waiting flow were made under the old options: AGGRESSIVE has its own.
  it "asks the rules again after the mode changed" do
    with_store do |store|
      a = active_analyzer(store)
      first, twin = {1, 2}.map { probe_capture_flow(store, HTML, target: "/a?q=1", body: "x") }
      a.backlog_offer(first)
      a.backlog_offer(twin)
      a.@active_retry[twin.row.id].keys.should_not be_nil
      a.set_mode(Gori::Probe::Mode::Aggressive)
      a.@active_retry[twin.row.id].keys.should be_nil
      a.stop
    end
  end

  # The queue holds ids, so what a flow became while it waited is found out here.
  it "gives back the keys of a flow deleted while it was queued" do
    with_store do |store|
      a = active_analyzer(store)
      flow = probe_capture_flow(store, HTML, target: "/a?q=1", body: "x")
      a.backlog_offer(flow).should be_true
      task = a.backlog_take
      store.delete_flow(flow.row.id)
      a.backlog_run(task)
      a.@active_queued_keys.should be_empty
      a.@active_seen.should be_empty
      a.stop
    end
  end

  it "keeps a queued flow owed when it cannot be read" do
    with_store do |store|
      a = active_analyzer(store)
      flow = probe_capture_flow(store, HTML, target: "/a?q=1", body: "x")
      a.backlog_offer(flow).should be_true
      task = a.backlog_take
      store.@db.exec("ALTER TABLE flows RENAME TO flows_away")
      a.backlog_run(task) # raising would end the worker
      a.@active_retry.keys.should eq([flow.row.id])
      a.@active_queued_keys.should be_empty
      a.@active_seen.should be_empty
      store.@db.exec("ALTER TABLE flows_away RENAME TO flows")
      a.stop
    end
  end

  # One dead host kept every other host's flows waiting for hours, a timeout per check.
  it "puts off the flows of an origin that stopped answering, and keeps what they are owed" do
    with_store do |store|
      a = active_analyzer(store)
      flows = %w[a b c d].map { |page| probe_capture_flow(store, HTML, target: "/#{page}?q=mug", body: "x") }
      flows.each { |f| a.backlog_offer(f).should be_true }
      silent = SilentSender.new(Gori::Fuzz::Origin.new("https", "acme.test", 443), ungated_outbound, false, false)
      a.backlog_sender(flows[0], silent)
      tasks = flows.map { a.backlog_take }

      a.backlog_run(tasks[0])
      silent.sent.should eq(Gori::Probe::Active::Breaker::SILENT_PROBES + 1)
      a.@active_retry[flows[0].row.id].keys.not_nil!.size.should eq(tasks[0].keys.size - 3)
      a.backlog_run(tasks[1])
      a.backlog_run(tasks[2])
      silent.sent.should eq(6)
      # Its own keys, on top of the per-host ones it was already waiting for `flows[0]` to settle.
      owed = a.@active_retry[flows[2].row.id].keys.not_nil!
      (tasks[2].keys - owed).should be_empty
      owed.size.should be > tasks[2].keys.size

      a.backlog_run(tasks[3]) # on hold by now: nothing is sent
      silent.sent.should eq(6)
      a.@active_retry.keys.sort!.should eq(flows.map(&.row.id))
      a.@active_queued_keys.should be_empty

      # Nor is any of them read while the hold lasts; a deleted flow is only noticed by loading it.
      store.delete_flow(flows[3].row.id)
      a.backlog_retry_active
      a.@active_retry.size.should eq(4)
      notices = [] of String
      while (e = a.events.receive?) && (notices << e.as(Gori::Probe::ErrorEvent).message)
        break if notices.last.includes?("paused")
      end
      notices.last.should eq("Probe active scan on acme.test paused: no answer, trying again in 1 min")
      a.stop
    end
  end
end
