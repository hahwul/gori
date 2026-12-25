require "../support/store"

# #1588 — `Store#ws_messages(match:)` narrows one flow's transcript in SQL, with the QL `ws`
# term's own per-message predicate, so the narrowed list reaches messages older than any
# display window.
describe "Gori::Store#ws_messages with a match" do
  it "keeps only the matching messages, newest-limited, and counts them" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
        method: "GET", target: "/s", http_version: "HTTP/1.1",
        head: "GET /s HTTP/1.1\r\nHost: ws.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.insert_ws_message(id, "out", 1, "hit-old".to_slice)
      30.times { |i| store.insert_ws_message(id, "in", 1, "noise #{i}".to_slice) }
      store.insert_ws_message(id, "in", 1, "[gori] hit notice".to_slice)
      store.insert_ws_message(id, "in", 1, "HIT-new".to_slice)

      store.insert_ws_message(id, "in", 1, %q({"m":"user\u0040example.com"}).to_slice)
      store.ws_messages(id, match: Gori::QL.ws_match("user@example.com").not_nil!).size.should eq(1)
      nested = "\\" * 47 + %q( \\\\\\\"id\\\\\\\")
      store.insert_ws_message(id, "in", 1, nested.to_slice)
      store.ws_messages(id, match: Gori::QL.ws_match(%q(\\\\\\\"id\\\\\\\")).not_nil!).size.should eq(1)
      store.@db.exec("DELETE FROM ws_messages WHERE id > (SELECT max(id) FROM ws_messages) - 2")

      match = Gori::QL.ws_match("hit").not_nil!
      store.ws_messages(id, match: match).map { |m| String.new(m.payload) }.should eq(["hit-old", "HIT-new"])
      # A window smaller than the transcript still reaches the oldest match.
      store.ws_messages(id, 5, match).map { |m| String.new(m.payload) }.should eq(["hit-old", "HIT-new"])
      store.ws_messages(id, 1, match).map { |m| String.new(m.payload) }.should eq(["HIT-new"])
      store.ws_messages_after(id, 0_i64, 1, match).map { |m| String.new(m.payload) }.should eq(["hit-old"])
      store.count_ws_messages(id, match).should eq(2)
      store.count_ws_messages(id).should eq(33)
      store.ws_messages(id, 5).size.should eq(5) # no match = the window, unchanged

      window = store.ws_history_window(id, 2, match)
      window.messages.map { |m| String.new(m.payload) }.should eq(["hit-old", "HIT-new"])
      cursor = {window.messages.last.id, window.matches}
      store.insert_ws_message(id, "in", 1, "more noise".to_slice)
      idle = store.ws_history_window(id, 2, match, cursor: cursor)
      idle.append.should be_true
      idle.messages.should be_empty
      idle.total.should eq(34)

      store.insert_ws_message(id, "in", 1, "hit-next".to_slice)
      delta = store.ws_history_window(id, 2, match, cursor: cursor)
      delta.append.should be_true
      delta.messages.map { |m| String.new(m.payload) }.should eq(["hit-next"])
      delta.matches.should eq(3)

      store.insert_ws_message(id, "in", 1, "hit-tail".to_slice)
      replacement = store.ws_history_window(id, 2, match, cursor: cursor)
      replacement.append.should be_false
      replacement.messages.map { |m| String.new(m.payload) }.should eq(["hit-next", "hit-tail"])
    end
  end
end

# The Probe reads a frame's first 64 KiB, and a frame may be 16 MiB.
describe "Gori::Store#ws_messages_after with a payload_max" do
  it "cuts only the payloads longer than it, an empty one included in the page" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
        method: "GET", target: "/s", http_version: "HTTP/1.1",
        head: "GET /s HTTP/1.1\r\nHost: ws.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      ["abcdef", "", "abcd", "xyz"].each { |t| store.insert_ws_message(id, "in", 2, t.to_slice) }

      read = ->(rows : Array(Gori::Store::WsMessage)) { rows.map { |m| String.new(m.payload) } }
      read.call(store.ws_messages_after(id, 0_i64, 9, payload_max: 4)).should eq(["abcd", "", "abcd", "xyz"])
      read.call(store.ws_messages_after(id, 0_i64, 9)).should eq(["abcdef", "", "abcd", "xyz"])
      match = Gori::QL.ws_match("abc").not_nil!
      read.call(store.ws_messages_after(id, 0_i64, 1, match, payload_max: 4)).should eq(["abcd"])
    end
  end
end
