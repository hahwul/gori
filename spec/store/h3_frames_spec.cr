require "../spec_helper"

# The frame log is one table for both protocols (#825): an intercepted HTTP/3 connection is
# a row with `alpn = h3`, and its frames sit beside HTTP/2's. What differs is in the frame
# itself — a varint type, a QUIC stream id, no flags — and that has to survive the round trip.
describe "Gori::Store HTTP/3 frame log" do
  it "keeps a frame's type, stream and payload, and drops a DATA payload for its length" do
    with_store do |store|
      conn = store.insert_h2_connection("acme.test", 443, "h3")
      headers = Bytes[0x00, 0x00, 0xd1, 0xd7]
      store.insert_h3_frame(conn, "out", Gori::Proxy::H3::Frame::SETTINGS, 2_i64, Bytes[0x01, 0x00])
      store.insert_h3_frame(conn, "out", Gori::Proxy::H3::Frame::HEADERS, 0_i64, headers)
      store.insert_h3_frame(conn, "out", Gori::Proxy::H3::Frame::DATA, 0_i64, "hello".to_slice)
      store.flush
      frames = store.h2_frames(conn)
      frames.map(&.type).should eq([4_i64, 1_i64, 0_i64])
      frames.map(&.stream_id).should eq([2_i64, 0_i64, 0_i64])
      frames.map(&.flags).should eq([0, 0, 0])
      frames[1].payload.should eq(headers)
      # A DATA frame's bytes are the flow's body already; the log keeps how many there were.
      frames[2].payload.should be_empty
      frames[2].length.should eq(5)
    end
  end

  # A reserved type is `0x1f * N + 0x21` for any N (RFC 9114 §7.2.8), and a peer exercising
  # "ignore what you do not know" picks a large one. A QUIC stream id runs to 2^62 as well.
  it "holds a type and a stream id far past what HTTP/2 has" do
    with_store do |store|
      conn = store.insert_h2_connection("acme.test", 443, "h3")
      grease = 0x1f_u64 * 0x1_0000_0000_u64 + 0x21_u64
      Gori::Proxy::H3::Frame.grease?(grease).should be_true
      store.insert_h3_frame(conn, "in", grease, 4_611_686_018_427_387_900_i64, "x".to_slice)
      store.flush
      frame = store.h2_frames(conn).first
      frame.type.should eq(grease.to_i64)
      frame.stream_id.should eq(4_611_686_018_427_387_900_i64)
      Gori::Proxy::H3::Frame.name(frame.type.to_u64).should start_with("GREASE(0x")
    end
  end

  it "logs nothing for a connection that has no row" do
    with_store do |store|
      store.insert_h3_frame(0_i64, "out", Gori::Proxy::H3::Frame::HEADERS, 0_i64, Bytes[0x00])
      store.flush
      store.h2_frames(0_i64).should be_empty
    end
  end
end
