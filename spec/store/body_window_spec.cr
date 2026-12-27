require "../support/store"

private def window_flow(store, body)
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
    method: "POST", target: "/", http_version: "HTTP/1.1",
    head: "POST / HTTP/1.1\r\n\r\n".to_slice, body: body, body_truncated: true,
    source: Gori::FlowSource::Kind::Proxy))
end

describe "Store#body_window" do
  it "joins just the requested interval across the two request columns" do
    with_store do |store|
      body = Bytes.new(80_000, 0x61_u8)
      body[0] = 0xff_u8
      id = window_flow(store, body)
      head = store.request_head(id).not_nil!
      window = store.body_window(id, request: true, repeater: false,
        offset: head.size.to_i64 - 2, limit: 4) { 0 }.as(Gori::Store::BodyWindow)
      window.total.should eq(head.size + body.size)
      window.bytes.should eq(Bytes[13, 10, 255, 97])
      window.truncated.should be_true
      last = store.body_window(id, request: true, repeater: false,
        offset: 79_999_i64, limit: 5) { |prefix| prefix.size }.as(Gori::Store::BodyWindow)
      last.total.should eq(body.size)
      last.bytes.should eq(Bytes[97])
    end
  end

  it "keeps the header and range in one snapshot and closes the handle before the next read" do
    with_store do |store|
      id = window_flow(store, nil)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "first".to_slice, body: Bytes.new(80_000, 1_u8), body_truncated: true))
      window = store.body_window(id, request: false, repeater: false, offset: 75_000_i64, limit: 2) do |head|
        head.should eq("first".to_slice)
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "next".to_slice, body: Bytes.new(90_000, 2_u8)))
        0
      end.as(Gori::Store::BodyWindow)
      window.bytes.should eq(Bytes[1, 1])
      window.total.should eq(80_000)
      window.truncated.should be_true
      fresh = store.body_window(id, request: false, repeater: false,
        offset: 75_000_i64, limit: 2) { 0 }.as(Gori::Store::BodyWindow)
      fresh.bytes.should eq(Bytes[2, 2])
      fresh.total.should eq(90_000)
      fresh.truncated.should be_false
    end
  end

  it "preserves embedded NULs and byte lengths on legacy Repeater TEXT rows" do
    with_store do |store|
      wire = "POST / HTTP/1.1\r\n\r\n한\0" + "z" * 80_000
      id = store.insert_repeater("https://a.test", wire.to_slice, false, true, nil, 0)
      store.@db.exec("UPDATE repeaters SET request = CAST(request AS TEXT) WHERE id = ?", id)
      parts = store.body_window(id, request: true, repeater: true, offset: 0_i64, limit: 4) { 0 }
      parts.should eq({nil, wire.to_slice, false})
    end
  end
end
