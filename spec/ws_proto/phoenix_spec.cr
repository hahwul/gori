require "../spec_helper"

private alias Phoenix = Gori::WsProto::Phoenix

private def phoenix_message(bytes : Bytes, direction = "out", opcode = 2)
  Gori::Store::WsMessage.new(0_i64, 1_i64, nil, 0_i64, direction, opcode, bytes)
end

private def phoenix_binary(kind : UInt8, fields : Array(String), data = Bytes[0, 255]) : Bytes
  Bytes[kind] + Bytes.new(fields.size) { |i| fields[i].bytesize.to_u8 } + fields.join.to_slice + data
end

describe Gori::WsProto::Phoenix do
  it "reads v2 topic, event, references and reply status without respelling numbers" do
    raw = %(["1","2","room:大厅","phx_reply",{"status":"ok","response":{"n":18446744073709551615,"n":1.5e400}}])
    msg = phoenix_message(raw.to_slice.dup, opcode: 1)
    frame = Gori::WsProto.from_messages([msg]).first
    frame.protocol.should eq("phoenix")
    frame.name.should eq("room:大厅")
    frame.kind.should eq("phx_reply")
    frame.id.should eq("2")
    frame.note.should eq("join_ref=1 · status=ok")
    frame.payload.should eq(%({"status":"ok","response":{"n":18446744073709551615,"n":1.5e400}}))
    msg.payload.should eq(raw.to_slice)
  end

  it "reads legacy v1 envelopes, numeric refs, broadcasts and heartbeats" do
    raws = [
      %({"topic":"room:lobby","event":"phx_join","ref":1,"payload":{}}),
      %([null,null,"room:lobby","new_msg",{"text":"hi"}]),
      %( \t[null,"3","phoenix","heartbeat",{}]\r\n),
    ]
    frames = Gori::WsProto.from_messages(raws.map { |r| phoenix_message(r.to_slice, opcode: 1) })
    frames.map(&.kind).should eq(["phx_join", "new_msg", "heartbeat"])
    frames.map(&.id).should eq(["1", nil, "3"])
    frames[1].note.should be_nil
  end

  it "reads client and server binary pushes using their different headers" do
    client = phoenix_binary(0_u8, ["1", "2", "room:大厅", "upload"])
    server = phoenix_binary(0_u8, ["1", "room:大厅", "download"])
    # A JSON lifecycle envelope earns the binary projection without guessing from bytes.
    join = phoenix_message(%(["1","1","room:大厅","phx_join",{}]).to_slice, opcode: 1)
    frames = Gori::WsProto.from_messages([join, phoenix_message(client), phoenix_message(server, "in")])
    frames.map(&.kind).should eq(["phx_join", "upload", "download"])
    frames[1].id.should eq("2")
    frames[2].id.should be_nil
    frames[1].name.should eq("room:大厅")
    frames[2].note.should eq("join_ref=1 · binary (base64)")
    frames[1].payload.should eq(%({"$bin":"AP8="}))
    client.should eq(phoenix_binary(0_u8, ["1", "2", "room:大厅", "upload"]))
  end

  it "reads binary replies and broadcasts, including empty data" do
    reply = phoenix_binary(1_u8, ["1", "7", "room:lobby", "ok"])
    broadcast = phoenix_binary(2_u8, ["room:lobby", "news"], Bytes.empty)
    frames = Gori::WsProto.from_messages([
      phoenix_message(reply, "in"), phoenix_message(broadcast, "in"),
    ])
    frames.map(&.kind).should eq(["phx_reply", "news"])
    frames[0].id.should eq("7")
    frames[0].note.should eq("join_ref=1 · status=ok · binary (base64)")
    frames[1].payload.should eq(%({"$bin":""}))
  end

  it "keeps ambiguous binary-only traffic raw" do
    broadcast = phoenix_binary(2_u8, ["room:lobby", "news"])
    Gori::WsProto.from_messages([phoenix_message(broadcast, "in")]).should be_empty
    Phoenix.hinted?("phoenix").should be_false
  end

  it "refuses truncated headers, invalid metadata and direction-incompatible binary kinds" do
    Phoenix.decode(Bytes[0, 1, 2], 2, "out").should be_nil
    Phoenix.decode(Bytes[2, 255, 1, 0], 2, "in").should be_nil
    Phoenix.decode(Bytes[2, 1, 1, 255, 65], 2, "in").should be_nil
    Phoenix.decode(phoenix_binary(1_u8, ["1", "2", "room:a", "ok"]), 2, "out").should be_nil
    Phoenix.decode(phoenix_binary(2_u8, ["room:a", "event"]), 2, "unknown").should be_nil
  end

  it "does not reinterpret arbitrary JSON or an invalid envelope as Phoenix" do
    [
      %([null,"1","room:a","phx_join"]),
      %([{},"1","room:a","phx_join",{}]),
      %([null,true,"room:a","phx_join",{}]),
      %([null,"1","room:a","phx_join",[]]),
      %([null,"1",7,"phx_join",{}]),
      %({"topic":"room:a","event":"phx_join","payload":{}}),
      %({"type":"ping"}),
      %([null,"1","room:a","phx_join",{}],2),
    ].each { |raw| Phoenix.decode(raw.to_slice, 1, "out").should be_nil }
    Phoenix.decode(Bytes.empty, 1, "out").should be_nil
    Phoenix.decode("[".to_slice, 1, "out").should be_nil
  end
end
