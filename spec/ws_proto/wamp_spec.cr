require "../spec_helper"

private alias Wamp = Gori::WsProto::Wamp

private def wamp_message(bytes : Bytes, opcode = 1, direction = "out")
  Gori::Store::WsMessage.new(0_i64, 1_i64, nil, 0_i64, direction, opcode, bytes)
end

describe Gori::WsProto::Wamp do
  it "enables JSON from a roles handshake and keeps exact arguments and options" do
    hello = wamp_message(%([1,"realm1",{"roles":{"caller":{"features":{"limit":18446744073709551615}}}}]).to_slice)
    raw = %([48,9007199254740992,{"receive_progress":true},"com.app.add",[18446744073709551615,1.5e400],{"x":1,"x":2}])
    call = wamp_message(raw.to_slice.dup)
    frames = Gori::WsProto.from_messages([hello, call])
    frames.map(&.kind).should eq(["HELLO", "CALL"])
    frames.map(&.name).should eq(["realm1", "com.app.add"])
    frames[1].id.should eq("9007199254740992")
    frames[1].payload.should eq(raw.sub("[48,", "["))
    call.payload.should eq(raw.to_slice)
  end

  it "requires session evidence for generic numeric arrays and never forces a malformed frame" do
    call = wamp_message(%([48,7,{},"com.app.add",[1,2]]).to_slice)
    Gori::WsProto.from_messages([call]).should be_empty
    Gori::WsProto.from_messages([call], ["wamp.2.json"]).first.name.should eq("com.app.add")
    bad = wamp_message(%([48,"7",{},"com.app.add"]).to_slice)
    Gori::WsProto.from_messages([bad], ["wamp.2.json"]).should be_empty
    Gori::WsProto.from_messages([wamp_message(%([1,"chat",{}]).to_slice)]).should be_empty
    Wamp.hinted?("wamp.1.json").should be_false
    Wamp.hinted?("wamp.2.json.batched").should be_false
  end

  it "decodes MessagePack with the same schema and preserves binary arguments and uint64s" do
    # [48, 7, {}, "com.add", [uint64::MAX, bin(00 ff)]]
    bytes = Bytes[0x95, 48, 7, 0x80, 0xa7] + "com.add".to_slice +
            Bytes[0x92, 0xcf, 255, 255, 255, 255, 255, 255, 255, 255, 0xc4, 2, 0, 255]
    msg = wamp_message(bytes.dup, 2)
    frame = Gori::WsProto.from_messages([msg], ["wamp.2.msgpack"]).first
    frame.kind.should eq("CALL")
    frame.name.should eq("com.add")
    frame.id.should eq("7")
    frame.payload.not_nil!.should contain("18446744073709551615")
    frame.payload.not_nil!.should contain(%({"$bin":"AP8="}))
    msg.payload.should eq(bytes)
    Wamp.decode(bytes[0...-1], 2).should be_nil
    Wamp.decode(bytes + Bytes[0xc0], 2).should be_nil
    Wamp.decode(bytes, 1).should be_nil
  end

  it "sniffs a binary HELLO and decodes later JSON and binary session records" do
    # [1, "r", {"roles": {"caller": {}}}]
    hello = Bytes[0x93, 1, 0xa1, 0x72, 0x81, 0xa5] + "roles".to_slice +
            Bytes[0x81, 0xa6] + "caller".to_slice + Bytes[0x80]
    result = Bytes[0x94, 50, 7, 0x80, 0x91, 3]
    frames = Gori::WsProto.from_messages([
      wamp_message(hello, 2), wamp_message(result, 2, "in"),
    ])
    frames.map(&.kind).should eq(["HELLO", "RESULT"])
    frames[0].name.should eq("r")
    frames[1].payload.should eq("[7,{},[3]]")
  end

  it "refuses MessagePack bin/ext wrappers where the schema requires a dictionary" do
    # [48, 7, bin(00), "p"]: bin's JSON view is an object, but its wire type is not map.
    Wamp.decode(Bytes[0x94, 48, 7, 0xc4, 1, 0, 0xa1, 0x70], 2).should be_nil
    Wamp.decode(Bytes[0x94, 48, 7, 0xd4, 1, 0, 0xa1, 0x70], 2).should be_nil
    # The same applies to kwargs: [50, 7, {}, [], bin(00)].
    Wamp.decode(Bytes[0x95, 50, 7, 0x80, 0x90, 0xc4, 1, 0], 2).should be_nil
  end

  it "names routed events and invocations when Details carries the actual URI" do
    event = Wamp.decode(%([36,7,11,{"topic":"com.room.news"},[1]]).to_slice, 1).not_nil!.first
    invocation = Wamp.decode(%([68,7,11,{"procedure":"com.math.add"},[1,2]]).to_slice, 1).not_nil!.first
    event.name.should eq("com.room.news")
    event.note.should eq("publication=11")
    invocation.name.should eq("com.math.add")
    invocation.note.should eq("registration=11")
  end

  it "covers subscription, publication, RPC, authentication and lifecycle kinds" do
    examples = {
      %([2,1,{"roles":{"dealer":{}}}])                                     => {"WELCOME", nil, "1"},
      %([3,{},"wamp.error.no_such_realm"])                                 => {"ABORT", "wamp.error.no_such_realm", nil},
      %([4,"ticket",{}])                                                   => {"CHALLENGE", "ticket", nil},
      %([5,"ticket-value",{}])                                             => {"AUTHENTICATE", nil, nil},
      %([6,{},"wamp.close.normal"])                                        => {"GOODBYE", "wamp.close.normal", nil},
      %([8,48,7,{},"wamp.error.no_such_procedure",[],{"reason":"absent"}]) => {"ERROR", "wamp.error.no_such_procedure", "7"},
      %([16,7,{},"com.topic",[1],{"x":2}])                                 => {"PUBLISH", "com.topic", "7"},
      %([17,7,11])                                                         => {"PUBLISHED", nil, "7"},
      %([32,7,{},"com.topic"])                                             => {"SUBSCRIBE", "com.topic", "7"},
      %([33,7,11])                                                         => {"SUBSCRIBED", nil, "7"},
      %([34,7,11])                                                         => {"UNSUBSCRIBE", nil, "7"},
      %([35,7])                                                            => {"UNSUBSCRIBED", nil, "7"},
      %([36,7,11,{},[1]])                                                  => {"EVENT", nil, "7"},
      %([49,7,{"mode":"kill"}])                                            => {"CANCEL", nil, "7"},
      %([50,7,{},[3]])                                                     => {"RESULT", nil, "7"},
      %([64,7,{},"com.add"])                                               => {"REGISTER", "com.add", "7"},
      %([65,7,11])                                                         => {"REGISTERED", nil, "7"},
      %([66,7,11])                                                         => {"UNREGISTER", nil, "7"},
      %([67,7])                                                            => {"UNREGISTERED", nil, "7"},
      %([68,7,11,{},[1,2]])                                                => {"INVOCATION", nil, "7"},
      %([69,7,{}])                                                         => {"INTERRUPT", nil, "7"},
      %([70,7,{},[],{"answer":3}])                                         => {"YIELD", nil, "7"},
    }
    examples.each do |raw, expected|
      d = Wamp.decode(raw.to_slice, 1).not_nil!.first
      {d.kind, d.name, d.id}.should eq(expected)
    end
    Wamp.decode(%([8,48,7,{},"app.error"]).to_slice, 1).not_nil!.first.note.should eq("request_type=CALL")
  end

  it "leaves unknown codes, invalid IDs and invalid required or optional field types raw" do
    [
      %([999,1,{}]), %([48,0,{},"p"]), %([48,-1,{},"p"]),
      %([48,9007199254740993,{},"p"]), %([48,1.0,{},"p"]),
      %([48,1,[],"p"]), %([48,1,{},7]), %([48,1,{},"p",{}]),
      %([48,1,{},"p",[],[]]), %([48,1,{},"p",[],{},9]),
      %([32,1,{},"p",[]]), %([8,99,1,{},"app.error"]),
      %([2,1,{}],2), %([2,1,{}]),
    ].each do |raw|
      if raw == "[2,1,{}]"
        Wamp.decode(raw.to_slice, 1).not_nil!.first.strong.should be_false
      else
        Wamp.decode(raw.to_slice, 1).should be_nil
      end
    end
    Wamp.decode(Bytes[0xdd, 255, 255, 255, 255], 2).should be_nil
    Wamp.decode(Bytes.empty, 2).should be_nil
  end
end
