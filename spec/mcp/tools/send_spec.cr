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

private def saved_send_codes(store : Gori::Store, body : String) : Array(String)
  with_page_origin(body) do |port|
    result = tools_for(store).call("send_request",
      JSON.parse(%({"url":"http://127.0.0.1:#{port}/admin","save_as_repeater":true,"allow_unscoped":true})))
    result.is_error.should be_false
  end
  store.probe_issues.map(&.code)
end

describe "MCP send_request(save_as_repeater) passive scan" do
  it "reports a planted marker the saved response renders" do
    with_store do |store|
      Gori::Probe::Planted.record(store, "reflected_param",
        [Gori::Probe::Active::Param.new("query", "name", "gq5ec0de01", minted: true)], "acme.test", nil)
      saved_send_codes(store, "<td>gq5ec0de01</td>").should contain("second_order_reflection")
    end
  end

  it "leaves a rule the operator disabled off, and runs their custom rules" do
    with_store do |store|
      Gori::Probe::Planted.record(store, "reflected_param",
        [Gori::Probe::Active::Param.new("query", "name", "gq5ec0de01", minted: true)], "acme.test", nil)
      store.set_probe_rule_enabled("second_order_reflection", false).should be_true
      rid = store.insert_probe_custom_rule("Build tag", "", "response", "body", "string", "build-7f3a",
        Gori::Store::Severity::Info)
      codes = saved_send_codes(store, "<td>gq5ec0de01</td><!-- build-7f3a -->")
      codes.should_not contain("second_order_reflection")
      codes.should contain("custom_p_#{rid}")
    end
  end
end
