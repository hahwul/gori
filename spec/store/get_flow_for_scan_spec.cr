require "../spec_helper"

private CAP = 16

private def insert(store : Gori::Store, type : String?, body : Bytes?, *, extra = "", request_body : Bytes? = nil) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443, method: "POST", target: "/a", http_version: "HTTP/1.1",
    head: "POST /a HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: request_body, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n#{extra}\r\n".to_slice, body: body,
    reason: "OK", content_type: type, duration_us: 1_i64))
  id
end

private def scan_size(store, type, body, **kw) : Int32?
  store.get_flow_for_scan(insert(store, type, body, **kw), CAP).not_nil!.response_body.try(&.size)
end

describe "Gori::Store#get_flow_for_scan" do
  long = Bytes.new(CAP * 3, &.to_u8)

  it "cuts a binary media response body, and nothing else of the flow" do
    with_store do |store|
      %w[image/png IMAGE/JPEG video/mp4 audio/mpeg font/woff2].each { |type| scan_size(store, type, long).should eq(CAP) }
      scan_size(store, "image/png; q=1", long).should eq(CAP)

      id = insert(store, "image/png", long, request_body: long)
      cut = store.get_flow_for_scan(id, CAP).not_nil!
      whole = store.get_flow(id).not_nil!
      cut.response_body.should eq(long[0, CAP])
      cut.request_body.should eq(long)
      cut.request_head.should eq(whole.request_head)
      cut.response_head.should eq(whole.response_head)
      cut.row.response_size.should eq(whole.row.response_size)
      cut.response_body_truncated?.should be_false
    end
  end

  it "reads a text, unknown or octet-stream body whole" do
    with_store do |store|
      ["image/svg+xml", "image/x+json", "text/html", "application/json", "application/octet-stream", nil].each do |type|
        scan_size(store, type, long).should eq(long.size), type.inspect
      end
    end
  end

  it "reads a body whole that has to be decoded first" do
    with_store do |store|
      {"Content-Encoding: gzip\r\n", "content-encoding: br\r\n", "Transfer-Encoding: chunked\r\n"}.each do |line|
        scan_size(store, "image/png", long, extra: line).should eq(long.size), line
      end
      scan_size(store, "image/png", long, extra: "Vary: Accept-Encoding\r\n").should eq(CAP)
    end
  end

  it "answers a short body, no body and no flow as get_flow does" do
    with_store do |store|
      scan_size(store, "image/png", long[0, CAP]).should eq(CAP)
      scan_size(store, "image/png", long[0, 3]).should eq(3)
      scan_size(store, "image/png", nil).should be_nil
      store.get_flow_for_scan(999_i64, CAP).should be_nil
    end
  end
end
