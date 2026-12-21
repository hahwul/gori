require "../../spec_helper"

private def with_page_origin(body : String, &)
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      Gori::Proxy::Codec::Http1.read_head(conn)
      conn << "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
      conn.flush rescue nil
      conn.close rescue nil
    end
  end
  begin
    yield server.local_address.port
  ensure
    server.close
  end
end

describe "MCP send_request(save_as_repeater) passive scan" do
  it "reports a planted marker the saved response renders" do
    with_store do |store|
      Gori::Probe::Planted.record(store, "reflected_param",
        [Gori::Probe::Active::Param.new("query", "name", "gq5ec0de01", minted: true)], "acme.test", nil)
      with_page_origin("<td>gq5ec0de01</td>") do |port|
        result = tools_for(store).call("send_request",
          JSON.parse(%({"url":"http://127.0.0.1:#{port}/admin","save_as_repeater":true,"allow_unscoped":true})))
        result.is_error.should be_false
        store.probe_issues.map(&.code).should contain("second_order_reflection")
      end
    end
  end
end
