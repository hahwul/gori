require "../spec_helper"

# `send_request{follow_redirects}` (DESIGN.md §7, 2026-11-29): the chain is the engine's
# (`spec/repeater/redirect_wire_spec.cr` pins its bytes); this is the MCP adapter — the argument,
# the result shape it shares with `gori run send -L --json`, the History rows and the scope rule.

private class MCPRedirectOrigin
  getter port : Int32
  getter seen = [] of String

  def initialize(@responses : Array(String))
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { serve }
  end

  private def serve : Nil
    i = 0
    while conn = @server.accept?
      buf = Bytes.new(16384)
      n = 0
      begin
        conn.read_timeout = 500.milliseconds
        n = conn.read(buf)
      rescue IO::Error
      end
      @seen << String.new(buf[0, n])
      begin
        conn << (@responses[i]? || @responses.last)
        conn.flush
      rescue IO::Error
      end
      i += 1
      conn.close rescue nil
    end
  rescue IO::Error
  end

  def close : Nil
    @server.close rescue nil
  end
end

private def found(location : String) : String
  "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
end

private DONE = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone"

describe "MCP send_request follow_redirects" do
  it "follows a same-origin then an in-scope cross-origin hop and reports the chain" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      b = MCPRedirectOrigin.new([DONE])
      a = MCPRedirectOrigin.new([found("/two"), found("http://127.0.0.1:#{b.port}/three")])
      begin
        r = tools_for(store).call("send_request", JSON.parse(%({"url":"http://127.0.0.1:#{a.port}/one",) +
                                                             %("headers":{"Cookie":"sid=1"},"follow_redirects":5})))
        r.is_error.should be_false
        j = JSON.parse(r.text)
        j["status"].as_i.should eq(200)
        hops = j["redirects"].as_a
        hops.size.should eq(2)
        hops[0]["status"].as_i.should eq(302)
        hops[0]["location"].as_s.should eq("/two")
        hops[0]["url"].as_s.should eq("http://127.0.0.1:#{a.port}/two")
        hops[0]["dropped_headers"].as_a.should be_empty
        hops[1]["cross_origin"].as_bool.should be_true
        hops[1]["dropped_headers"].as_a.map(&.as_s).should eq(["Cookie"])
        hops[1]["flow_id"].as_i64.should be > j["recorded_flow_id"].as_i64
        j["redirects_stopped"]?.should be_nil
        a.seen[1].should contain("Cookie: sid=1")
        b.seen[0].should_not contain("Cookie")
        # Every hop is on the record, after the request the caller named.
        store.count.should eq(3)
      ensure
        a.close
        b.close
      end
    end
  end

  it "does not carry allow_unscoped to an origin the response chose" do
    with_store do |store|
      b = MCPRedirectOrigin.new([DONE])
      a = MCPRedirectOrigin.new([found("http://127.0.0.1:#{b.port}/elsewhere")])
      begin
        r = tools_for(store).call("send_request", JSON.parse(%({"url":"http://127.0.0.1:#{a.port}/",) +
                                                             %("allow_unscoped":true,"follow_redirects":3})))
        # The caller's own request was answered: the refused hop is a note, not a failure.
        r.is_error.should be_false
        j = JSON.parse(r.text)
        j["status"].as_i.should eq(302)
        j["redirects"].as_a.size.should eq(1)
        j["redirects"][0]["error"].as_s.should contain("out of the project scope")
        j["redirects"][0]["error"].as_s.should_not contain("allow_unscoped")
        j["redirects_stopped"].as_s.should start_with(Gori::Repeater::Redirect::HOP_REFUSED)
        b.seen.should be_empty
        store.count.should eq(1)
      ensure
        a.close
        b.close
      end
    end
  end

  it "stops a loop at the limit" do
    with_store do |store|
      a = MCPRedirectOrigin.new([found("/again")])
      begin
        r = tools_for(store).call("send_request", JSON.parse(%({"url":"http://127.0.0.1:#{a.port}/",) +
                                                             %("allow_unscoped":true,"follow_redirects":1})))
        j = JSON.parse(r.text)
        j["redirects"].as_a.size.should eq(1)
        j["redirects_stopped"].as_s.should contain("limit (1)")
        a.seen.size.should eq(2)
      ensure
        a.close
      end
    end
  end

  it "leaves the result shape alone when the option is off" do
    with_store do |store|
      a = MCPRedirectOrigin.new([found("/next")])
      begin
        r = tools_for(store).call("send_request", JSON.parse(%({"url":"http://127.0.0.1:#{a.port}/","allow_unscoped":true})))
        j = JSON.parse(r.text)
        j["status"].as_i.should eq(302)
        j["redirects"]?.should be_nil
        a.seen.size.should eq(1)
      ensure
        a.close
      end
    end
  end

  it "refuses the option beside the knobs a redirect cannot apply to, before sending" do
    with_store do |store|
      tools = tools_for(store)
      [%("h2_fields":[[":method","GET"],[":path","/"]]), %("grpc_fields":["1:varint=1"]), %("sse_max_events":3)].each do |extra|
        r = tools.call("send_request", JSON.parse(%({"url":"http://127.0.0.1:1/","allow_unscoped":true,"follow_redirects":2,#{extra}})))
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
        r.field.should eq("follow_redirects")
      end
      r = tools.call("send_request", JSON.parse(%({"url":"http://127.0.0.1:1/","allow_unscoped":true,"follow_redirects":-1})))
      r.is_error.should be_true
      store.count.should eq(0)
    end
  end

  # Review finding 8: a cut body is paged from the last hop's row only when its response was
  # read back off that row (`record_outbound_response`), not merely because a row exists.
  it "points `more` at the last hop's row, through the recorder that reads it back" do
    with_store do |store|
      big = "x" * 20_000
      a = MCPRedirectOrigin.new([found("/two"), "HTTP/1.1 200 OK\r\nContent-Length: #{big.size}\r\nConnection: close\r\n\r\n#{big}"])
      begin
        r = tools_for(store).call("send_request", JSON.parse(%({"url":"http://127.0.0.1:#{a.port}/",) +
                                                             %("allow_unscoped":true,"follow_redirects":2})))
        j = JSON.parse(r.text)
        hop_flow = j["redirects"][0]["flow_id"].as_i64
        j["body"]["more"].as_s.should contain("flow_id: #{hop_flow}")
      ensure
        a.close
      end
      src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "mcp", "tools", "send.cr"))
      src.should contain("{fid, record_outbound_response(fid, hop_result)}")
      src.should contain("final_flow_saved = last.flow_id, last.response_saved")
    end
  end
end
