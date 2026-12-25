require "../spec_helper"
require "socket"

# What the MCP tools answer while a second gori holds the project's one writer slot, which is the
# normal deployment (a TUI capturing, an agent driving `gori mcp` beside it): a `body:` query is
# answered in full, since it reads the bodies the index has not reached, and `send_request`, whose
# flow has to be recorded first, refuses as busy rather than as INVALID_ARGUMENT.
#
# The peer connection here stands in for that second gori: SQLite locks per CONNECTION, so one
# pool holding BEGIN IMMEDIATE is the same contention a second process produces. `busy_timeout=1`
# is what makes these examples fast — the real 5 s wait is the thing being skipped, not tested.
private def contended_store(&)
  path = File.tempname("gori-mcp-busy", ".db")
  store = Gori::Store.open(path, background_index: false, busy_timeout_ms: 1)
  peer = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=1")
  begin
    yield store, peer
  ensure
    # On a fiber with a timeout: the failures behind these examples leave the writer wedged, and
    # a spec that reproduces THAT by hanging reports nothing at all (crystal spec block-buffers).
    done = Channel(Nil).new(1)
    spawn do
      store.close
      done.send(nil)
    end
    select
    when done.receive
      # closed cleanly
    when timeout(20.seconds)
      # leaked on purpose: a wedged writer must fail the example, never hang the run
    end
    peer.close rescue nil
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# Takes the WAL write lock the way a peer gori's writer would, runs the block, gives it back.
private def while_peer_writes(peer : DB::Database, &)
  lock = peer.checkout
  lock.exec("BEGIN IMMEDIATE")
  begin
    yield
  ensure
    lock.exec("ROLLBACK") rescue nil
    lock.release rescue nil
  end
end

# A completed flow whose response body carries `needle`, not indexed yet.
private def seed_body_flow(store, needle : String, target : String = "/a") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  body = "<html><body>#{needle} lives here</body></html>"
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
    body: body.to_slice, reason: "OK", content_type: "text/html", duration_us: 1_i64))
  id
end

private def call_result(tools, name, args : String) : Gori::MCP::Tools::Result
  tools.call(name, JSON.parse(args))
end

# An origin that accepts and immediately closes, counting every connection it saw. The COUNT is
# the assertion for "without sending": a PROJECT_BUSY code proves what the tool answered, not
# that it kept the request off the wire.
private class CountingOrigin
  getter accepts = 0
  getter port : Int32

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while conn = @server.accept?
        @accepts += 1
        conn.close rescue nil
      end
    end
  end

  def close : Nil
    @server.close rescue nil
  end
end

describe "MCP body: queries while the writer is busy" do
  it "list_history and list_sitemap answer in full from a store that cannot index" do
    contended_store do |store, peer|
      id = seed_body_flow(store, "needleone", target: "/listed")
      store.index_backlog.should eq(1)
      tools = tools_for(store)
      while_peer_writes(peer) do
        history = call_result(tools, "list_history", %({"query":"body:needleone"}))
        history.is_error.should be_false
        JSON.parse(history.text)["flows"].as_a.map(&.["id"].as_i64).should eq([id])
        sitemap = call_result(tools, "list_sitemap", %({"query":"body:needleone"}))
        sitemap.is_error.should be_false
        sitemap.text.should contain("/listed")
      end
      store.index_backlog.should eq(1)
    end
  end
end

describe "MCP send_request when the History row cannot commit" do
  it "answers a retryable PROJECT_BUSY and sends NOTHING" do
    origin = CountingOrigin.new
    begin
      contended_store do |store, peer|
        tools = tools_for(store)
        r = uninitialized Gori::MCP::Tools::Result
        while_peer_writes(peer) do
          r = call_result(tools, "send_request",
            %({"url":"http://127.0.0.1:#{origin.port}/pay","method":"POST","body":"charge=1",) +
            %("timeout_ms":400,"allow_unscoped":true}))
        end

        r.is_error.should be_true
        # HEAD: INVALID_ARGUMENT, from `call`'s Gori::Error arm — an agent reads that as "my
        # arguments are wrong" and rewrites a request that was correct.
        r.error_code.should eq("PROJECT_BUSY")
        r.retryable.should be_true
        r.text.should contain("NOTHING was sent")

        # The half a code cannot prove. `record_outbound_request` runs BEFORE `plan.send_wire`,
        # so the refusal has to be the reason the socket was never opened.
        origin.accepts.should eq(0)
        store.count.should eq(0)
      end
    ensure
      origin.close
    end
  end

  # The complement: with the writer free the same call records its flow and does send. Without
  # this, a guard that refused every send would pass the example above.
  it "records the flow and sends when the writer is free" do
    origin = CountingOrigin.new
    begin
      contended_store do |store, _peer|
        tools = tools_for(store)
        r = call_result(tools, "send_request",
          %({"url":"http://127.0.0.1:#{origin.port}/pay","method":"POST","body":"charge=1",) +
          %("timeout_ms":400,"allow_unscoped":true}))
        # The origin closes without answering, so the SEND fails — `is_error` tracks that, not
        # the recording. What matters here is that the row exists and the socket was opened.
        r.error_code.should_not eq("PROJECT_BUSY")
        store.count.should eq(1)
        origin.accepts.should eq(1)
      end
    ensure
      origin.close
    end
  end
end
