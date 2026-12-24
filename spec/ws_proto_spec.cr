require "./spec_helper"

private alias WP = Gori::WsProto

private RS  = "\u{1e}"
private NUL = "\u{0}"

private def frame(payload : String, direction = "out", opcode = 1) : Gori::Store::WsMessage
  Gori::Store::WsMessage.new(0_i64, 1_i64, nil, 0_i64, direction, opcode, payload.to_slice)
end

private def binary_frame(payload : Bytes, direction = "out") : Gori::Store::WsMessage
  Gori::Store::WsMessage.new(0_i64, 1_i64, nil, 0_i64, direction, 2, payload)
end

private def decode(payloads : Array(String), subprotocols : Array(String)? = nil) : Array(WP::Frame)
  WP.from_messages(payloads.map { |p| frame(p) }, subprotocols)
end

# One WebSocket message carrying one SockJS `a` array of `inner`.
private def sockjs(*inner : String) : String
  "a" + inner.to_a.to_json
end

# gori decoded exactly one WebSocket subprotocol — GraphQL-over-WS — and every other
# real-time framing rode raw: a Socket.IO event as `42["chat",{…}]`, a SignalR hub invocation
# as an 0x1e-terminated blob, a STOMP frame as a text lump. Those envelopes carry the names
# the interesting work is done on (event enumeration, hub-method authorization), so the
# operator was reading them by eye on the one tool built to read framings for them.
describe Gori::WsProto do
  describe "Socket.IO" do
    it "reads an event's name and arguments out of the stacked envelopes" do
      fs = decode([%(42["chat message",{"room":"general","body":"hi"}])])
      fs.size.should eq(1)
      fs[0].protocol.should eq("socketio")
      fs[0].kind.should eq("event")
      fs[0].name.should eq("chat message")
      fs[0].payload.should eq(%([{"room":"general","body":"hi"}]))
    end

    # `[<attachments>-][<namespace>,][<ack id>]` are all optional and all run together in
    # front of the JSON, so the parse is a strict left-to-right consume or nothing.
    it "consumes the namespace and the ack id in front of the payload" do
      fs = decode([%(42/admin,3["ban",{"user":7}])])
      fs[0].name.should eq("ban")
      fs[0].id.should eq("3")
      fs[0].note.should eq("ns=/admin")
      fs[0].payload.should eq(%([{"user":7}]))
    end

    it "reads a binary event's attachment count" do
      fs = decode([%(451-["upload",{"_placeholder":true,"num":0}])])
      fs[0].kind.should eq("binary_event")
      fs[0].name.should eq("upload")
      fs[0].note.should eq("attachments=1")
    end

    it "reads the Engine.IO handshake and the transport frames around the events" do
      fs = decode([%(0{"sid":"lv_VI97","pingInterval":25000}), "2", "3", "40", "41"])
      fs.map(&.kind).should eq(["open", "ping", "pong", "connect", "disconnect"])
      fs[0].id.should eq("lv_VI97")
    end

    # A `2` heartbeat is ONE ASCII digit. A chat app that sends numeric ids as text frames
    # would light up the Socket.IO pane on every one of them, so a weak frame may never
    # enable the decoder by itself — only an unmistakable envelope can.
    it "does not claim a transcript whose only Socket.IO-shaped frames are bare digits" do
      decode(["2", "3", "40", "41", %({"type":"chat","text":"2"})]).should be_empty
    end

    it "falls through rather than guessing when the digits lead nowhere" do
      WP::SocketIo.decode("42".to_slice).should be_nil         # EVENT with no array
      WP::SocketIo.decode("4200".to_slice).should be_nil       # …nor after an ack id
      WP::SocketIo.decode(%(42{"a":1}).to_slice).should be_nil # an object is not an event
      WP::SocketIo.decode("7".to_slice).should be_nil          # no such Engine.IO type
      WP::SocketIo.decode("2hello".to_slice).should be_nil     # ping carries nothing but "probe"
    end
  end

  describe "SignalR" do
    it "reads a hub invocation's target and arguments" do
      fs = decode([%({"type":1,"invocationId":"0","target":"SendMessage","arguments":["a","hi"]}) + RS])
      fs[0].protocol.should eq("signalr")
      fs[0].kind.should eq("invocation")
      fs[0].name.should eq("SendMessage")
      fs[0].id.should eq("0")
      fs[0].payload.should eq(%(["a","hi"]))
    end

    it "reads the handshake and the lifecycle records" do
      fs = decode([
        %({"protocol":"json","version":1}) + RS,
        "{}" + RS,
        %({"type":6}) + RS,
        %({"type":3,"invocationId":"0","error":"nope"}) + RS,
        %({"type":7,"error":"boom"}) + RS,
      ])
      fs.map(&.kind).should eq(["handshake", "handshake_response", "ping", "completion", "close"])
      fs[0].note.should eq("json v1")
      fs[3].note.should eq("nope")
    end

    # One frame, several records — the separator TERMINATES each, so a reader that treated the
    # frame as one document would see only the first invocation of a batch.
    it "splits the records one frame packs behind the separator" do
      fs = decode([%({"type":1,"target":"A","arguments":[]}) + RS + %({"type":1,"target":"B","arguments":[]}) + RS])
      fs.map(&.name).should eq(["A", "B"])
      fs.map(&.index).should eq([1, 1]) # both point back at the one frame they came out of
    end

    # SignalR tells servers to ignore unknown message types for forward compatibility, so one
    # `{"type":99}` from a newer hub must not take the real invocations packed beside it down.
    it "keeps the records it read when one in the same frame is unreadable" do
      fs = decode([%({"type":1,"target":"A","arguments":[]}) + RS + %({"type":99}) + RS])
      fs.map(&.name).should eq(["A", nil])
      fs[1].kind.should eq("unreadable")
      fs[1].note.should_not be_nil # the row exists so the gap is visible, not silent
    end

    it "still falls through to raw when a frame yields nothing readable" do
      decode([%({"type":99}) + RS, %({"type":98}) + RS]).should be_empty
    end

    it "splits non-ASCII records on byte offsets, past empty records" do
      fs = decode([%({"type":1,"target":"Senden","arguments":["é"]}) + RS + RS +
                   %({"type":1,"target":"Grüßen","arguments":[]}) + RS])
      fs.map(&.name).should eq(["Senden", "Grüßen"])
      fs[0].payload.should eq(%(["é"]))
    end

    # A char offset into a non-ASCII String walks from byte 0 on every call, and empty records
    # did not count against MAX_RECORDS: this frame took ~4 s before the fix (1 MiB: an hour
    # of a frozen scheduler). Generous bound; the fix is well under a millisecond.
    it "decodes a non-ASCII frame of empty records in bounded time" do
      payload = ("é" + RS * 32_768).to_slice
      elapsed = Time.measure { WP::SignalR.decode(payload).should be_nil }
      elapsed.should be < 1.5.seconds
    end

    # A raise per record: 64 of them in each of 10,000 frames stopped the scheduler for 21 s.
    # 2,000 frames took over 4 s.
    it "reads past frames of broken records without raising for each one" do
      msgs = [frame(%({"type":6}) + RS)] + Array.new(2_000) { frame(("[" + RS) * 64) }
      elapsed = Time.measure { WP.from_messages(msgs).map(&.kind).should eq(["ping"]) }
      elapsed.should be < 1.5.seconds
    end

    it "requires the record separator, so ordinary JSON is not a hub message" do
      WP::SignalR.decode(%({"type":1,"target":"A","arguments":[]}).to_slice).should be_nil
      decode([%({"type":1,"target":"A","arguments":[]})]).should be_empty
    end
  end

  describe "SignalR MessagePack" do
    it "decodes a length-prefixed binary invocation and preserves its wire bytes" do
      # [1, {}, "0", "Send", ["hi"]], preceded by its SignalR varint length.
      body = Bytes[0x95, 0x01, 0x80, 0xa1, 0x30, 0xa4, 0x53, 0x65, 0x6e, 0x64,
        0x91, 0xa2, 0x68, 0x69]
      wire = Bytes[body.size.to_u8] + body
      msg = binary_frame(wire)
      fs = WP.from_messages([msg])
      fs.size.should eq(1)
      fs[0].protocol.should eq("signalr")
      fs[0].name.should eq("Send")
      fs[0].id.should eq("0")
      fs[0].payload.should eq(%(["hi"]))
      msg.payload.should eq(wire)
    end

    it "reads batched records and leaves a malformed tail visible" do
      body = Bytes[0x95, 0x01, 0x80, 0xc0, 0xa1, 0x41, 0x90]
      wire = Bytes[body.size.to_u8] + body + Bytes[body.size.to_u8] + body + Bytes[0x80]
      fs = WP.from_messages([binary_frame(wire)])
      fs.map(&.kind).should eq(["invocation", "invocation", "unreadable"])
      fs.map(&.name).should eq(["A", "A", nil])
      WP::SignalRMessagePack.decode(Bytes[0x80]).should be_nil
    end

    it "uses the handshake hint for a binary ping but does not guess without it" do
      ping = binary_frame(Bytes[0x02, 0x91, 0x06])
      WP.from_messages([ping]).should be_empty
      WP.from_messages([ping], ["messagepack.signalr"]).map(&.kind).should eq(["ping"])
    end

    it "rejects an oversized SignalR length prefix before parsing" do
      WP::SignalRMessagePack.decode(Bytes[0xff, 0xff, 0xff, 0xff, 0x0f]).should be_nil
    end

    it "reads a multi-byte length and only reports an actual record beyond the cap" do
      body = Bytes[0x95, 0x01, 0x80, 0xc0, 0xa1, 0x41, 0x91, 0xd9, 0x80] + Bytes.new(128, 'x'.ord.to_u8)
      packet = Bytes[0x89, 0x01] + body
      WP.from_messages([binary_frame(packet)]).first.payload.should eq(%(["#{"x" * 128}"]))

      many = IO::Memory.new
      WP::MAX_RECORDS.times { many.write(Bytes[0x02, 0x91, 0x06]) }
      WP.from_messages([binary_frame(many.to_slice + Bytes[0x80])], ["messagepack.signalr"])
        .map(&.kind).should eq(Array.new(WP::MAX_RECORDS, "ping"))
      WP.from_messages([binary_frame(many.to_slice + Bytes[0x02, 0x91, 0x06])], ["messagepack.signalr"])
        .last.kind.should eq("truncated")
    end

    it "leaves an expanding MessagePack argument in the raw transcript" do
      nested = IO::Memory.new
      29.times { nested.write_byte(0x81_u8) }
      30.times { nested.write_byte(0xc0_u8) }
      body = Bytes[0x95, 0x01, 0x80, 0xc0, 0xa1, 0x41, 0x91] + nested.to_slice
      message = binary_frame(Bytes[body.size.to_u8] + body)
      WP.from_messages([message], ["messagepack.signalr"]).should be_empty
      message.payload.should eq(Bytes[body.size.to_u8] + body)
    end

    it "leaves a single oversized rendered argument in the raw transcript" do
      body = Bytes[0x95, 0x01, 0x80, 0xc0, 0xa1, 0x41, 0x91,
        0xdb, 0x00, 0x02, 0x00, 0x00] + Bytes.new(131_072, 'x'.ord.to_u8)
      message = binary_frame(Bytes[0x8c, 0x80, 0x08] + body)
      WP.from_messages([message], ["messagepack.signalr"]).should be_empty
    end
  end

  describe "MQTT over WebSocket" do
    it "reads CONNECT and PUBLISH in binary frames" do
      connect = Bytes[0x10, 0x0f, 0x00, 0x04, 0x4d, 0x51, 0x54, 0x54,
        0x04, 0x02, 0x00, 0x3c, 0x00, 0x03, 0x61, 0x62, 0x63]
      publish = Bytes[0x32, 0x0d, 0x00, 0x04, 0x74, 0x65, 0x73, 0x74,
        0x00, 0x07, 0x68, 0x65, 0x6c, 0x6c, 0x6f]
      fs = WP.from_messages([binary_frame(connect), binary_frame(publish)])
      fs.map(&.kind).should eq(["CONNECT", "PUBLISH"])
      fs.map(&.name).should eq(["abc", "test"])
      fs[1].id.should eq("7")
      fs[1].payload.should eq("hello")
    end

    it "requires a CONNECT or subprotocol hint for short control packets" do
      ping = binary_frame(Bytes[0xc0, 0x00])
      WP.from_messages([ping]).should be_empty
      WP.from_messages([ping], ["mqtt"]).map(&.kind).should eq(["PINGREQ"])
      WP.from_messages([binary_frame(Bytes[0x10, 0xff])], ["mqtt"]).should be_empty
    end

    it "skips MQTT 5 properties before a published payload" do
      connect = Bytes[0x10, 0x10, 0x00, 0x04, 0x4d, 0x51, 0x54, 0x54,
        0x05, 0x02, 0x00, 0x3c, 0x00, 0x00, 0x03, 0x61, 0x62, 0x63]
      publish = Bytes[0x30, 0x09, 0x00, 0x04, 0x74, 0x65, 0x73, 0x74,
        0x00, 0x68, 0x69]
      fs = WP.from_messages([binary_frame(connect), binary_frame(publish)])
      fs.map(&.kind).should eq(["CONNECT", "PUBLISH"])
      fs[1].name.should eq("test")
      fs[1].payload.should eq("hi")
    end

    it "retains a valid hinted packet before a malformed tail" do
      fs = WP.from_messages([binary_frame(Bytes[0xc0, 0x00, 0xff])], ["mqtt"])
      fs.map(&.kind).should eq(["PINGREQ", "unreadable"])
    end

    it "reads a multi-byte remaining length and only reports a complete extra packet" do
      publish = Bytes[0x30, 0x88, 0x01, 0x00, 0x04, 0x74, 0x65, 0x73, 0x74] + Bytes.new(130, 'x'.ord.to_u8)
      WP.from_messages([binary_frame(publish)], ["mqtt"]).first.payload.should eq("x" * 130)

      many = IO::Memory.new
      WP::MAX_RECORDS.times { many.write(Bytes[0xc0, 0x00]) }
      WP.from_messages([binary_frame(many.to_slice + Bytes[0xff])], ["mqtt"])
        .map(&.kind).should eq(Array.new(WP::MAX_RECORDS, "PINGREQ"))
      WP.from_messages([binary_frame(many.to_slice + Bytes[0xd0, 0x00])], ["mqtt"])
        .last.kind.should eq("truncated")
    end
  end

  describe "STOMP" do
    it "reads the command, headers, destination and body" do
      fs = decode(["SEND\ndestination:/app/chat\ncontent-type:application/json\n\n" +
                   %({"body":"hi"}) + NUL])
      fs[0].protocol.should eq("stomp")
      fs[0].kind.should eq("SEND")
      fs[0].name.should eq("/app/chat")
      fs[0].payload.should eq("destination: /app/chat\ncontent-type: application/json\n\n" + %({"body":"hi"}))
    end

    # `id`, `receipt-id` and `message-id` are different claims; a bare number in the pane
    # would flatten them into one.
    it "names which header the correlation id came from" do
      fs = decode(["SUBSCRIBE\nid:sub-0\ndestination:/topic/x\n\n" + NUL,
                   "MESSAGE\nsubscription:sub-0\nmessage-id:7\ndestination:/topic/x\n\nhi" + NUL])
      fs[0].id.should eq("sub-0")
      fs[0].note.should be_nil # a plain `id` needs no qualifier
      fs[1].id.should eq("7")
      fs[1].note.should eq("message-id")
    end

    it "unescapes 1.2 header values but leaves CONNECT alone, as the spec requires" do
      decode(["ERROR\nmessage:Access\\cdenied\n\n" + NUL])[0].payload.should eq("message: Access:denied")
      decode(["CONNECT\npasscode:a\\cb\n\n" + NUL,
              "SEND\ndestination:/x\n\n" + NUL])[0].payload.should eq("passcode: a\\cb")
    end

    it "keeps literal backslashes in STOMP 1.0, including inside a SockJS batch" do
      text = "SEND\ndestination:/foo\\cbar\nx\\ckey:a\\nb\n\nhi#{NUL}"
      fs = decode([text, sockjs(text)], ["v10.stomp"])
      fs.map(&.name).should eq(["/foo\\cbar", "/foo\\cbar"])
      fs.each { |f| f.payload.should eq("destination: /foo\\cbar\nx\\ckey: a\\nb\n\nhi") }
      decode([text], ["v11.stomp"]).first.name.should eq("/foo:bar")
      decode([text]).first.name.should eq("/foo:bar")
    end

    it "uses the server's STOMP selection when the request offers several versions" do
      req = "GET / HTTP/1.1\r\nSec-WebSocket-Protocol: v12.stomp, v10.stomp\r\n\r\n"
      text = "SEND\ndestination:/foo\\cbar\n\nhi#{NUL}"
      {"v10.stomp" => "/foo\\cbar", "v12.stomp" => "/foo:bar"}.each do |version, expected|
        resp = "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Protocol: #{version}\r\n\r\n"
        decode([text], WP.subprotocols(req.to_slice, resp.to_slice)).first.name.should eq(expected)
      end
      decode([text], WP.subprotocols(req.to_slice, nil)).first.name.should eq("/foo:bar")
    end

    it "distinguishes a capped STOMP batch from an incomplete tail" do
      one = "RECEIPT\nreceipt-id:1\n\n#{NUL}"
      full = one * WP::MAX_RECORDS
      decode([full + "\r\n"]).map(&.kind).should eq(Array.new(WP::MAX_RECORDS, "RECEIPT"))
      decode([full + "partial"]).last.kind.should eq("unreadable")
      fs = decode([full + one])
      fs.map(&.kind).should eq(Array.new(WP::MAX_RECORDS, "RECEIPT") + ["truncated"])
      WP.summary(fs).should eq("#{WP::MAX_RECORDS} frames (cap reached) · STOMP")
    end

    # §3.2 makes `content-length` authoritative exactly so a body MAY contain NUL bytes — a
    # broker relaying a binary payload sends them. Splitting on every NUL cut such a frame in
    # half, and the unreadable half discarded the whole WebSocket message with it.
    it "honours content-length, so a NUL inside a body is not a frame boundary" do
      fs = decode(["SEND\ndestination:/x\ncontent-length:3\n\na" + NUL + "b" + NUL])
      fs.size.should eq(1)
      fs[0].name.should eq("/x")

      # …and the sibling packed alongside it survives, which is what actually went missing.
      packed = decode(["SEND\ndestination:/ok\n\nhi" + NUL +
                       "SEND\ndestination:/x\ncontent-length:3\n\na" + NUL + "b" + NUL])
      packed.map(&.name).should eq(["/ok", "/x"])
    end

    # A declared length that does not land on the terminator is a lie about the frame, not a
    # longer frame: fall through to raw rather than re-guess the boundary.
    it "refuses a content-length that does not reach the terminator" do
      WP::Stomp.decode("SEND\ndestination:/x\ncontent-length:99\n\nhi#{NUL}".to_slice).should be_nil
    end

    it "requires the NUL terminator, so an uppercase word is not a frame" do
      WP::Stomp.decode("SEND\ndestination:/app/chat\n\nhi".to_slice).should be_nil
      WP::Stomp.decode("SENDING\ndestination:/x\n\n#{NUL}".to_slice).should be_nil
      # …and a message whose TAIL is junk keeps the complete frame in front of it, with the
      # tail reported rather than dropped: discarding the whole message over its tail is what
      # lost a valid frame's siblings.
      tail = WP::Stomp.decode("SEND\ndestination:/x\n\nhi#{NUL}trailing".to_slice).not_nil!
      tail.map(&.kind).should eq(["SEND", "unreadable"])
    end

    # A bare EOL is real STOMP traffic but could be any protocol's whitespace, so on its own
    # it decodes nothing — until the handshake names the subprotocol, which is exactly what a
    # hint is for.
    it "decodes a heartbeat-only session only when the handshake named STOMP" do
      decode(["\n", "\n"]).should be_empty
      fs = decode(["\n", "\n"], ["v12.stomp"])
      fs.map(&.kind).should eq(["heartbeat", "heartbeat"])
    end
  end

  describe "SockJS" do
    # SockJS's whole job is wrapping another protocol, so decoding only the envelope would
    # tell the operator nothing the raw frame did not already say.
    it "unwraps the array and hands each message to the protocol inside it" do
      fs = decode(["o", sockjs(%(42["chat",{"body":"hi"}])), "h"])
      fs.map(&.protocol).should eq(["sockjs", "socketio", "sockjs"])
      fs[1].via.should eq("sockjs")
      fs[1].name.should eq("chat")
      fs[1].index.should eq(2) # still pointing at the frame it arrived in
    end

    it "unwraps every message a batched frame carries" do
      fs = decode([sockjs("SEND\ndestination:/a\n\n" + NUL, "SEND\ndestination:/b\n\n" + NUL)])
      fs.map(&.name).should eq(["/a", "/b"])
      fs.map(&.protocol).uniq!.should eq(["stomp"])
    end

    # An inner payload nothing claims is still worth showing UNWRAPPED — `a["…\"…\"…"]` is
    # the one form the raw MESSAGES pane renders unreadably.
    it "keeps a message no decoder claims, as an unwrapped SockJS message" do
      fs = decode([sockjs(%(42["chat",{}])), sockjs("just some text")])
      fs[1].protocol.should eq("sockjs")
      fs[1].kind.should eq("message")
      fs[1].payload.should eq("just some text")
      fs[1].via.should be_nil
    end

    it "reads the close frame's code and reason" do
      fs = decode([sockjs(%(42["chat",{}])), %(c[3000,"Go away!"])])
      fs[1].kind.should eq("close")
      fs[1].id.should eq("3000")
      fs[1].note.should eq("Go away!")
    end

    # `o` and `h` are one ASCII letter each.
    it "does not claim a transcript of bare letters" do
      decode(["o", "h", "h", "h"]).should be_empty
    end
  end

  describe "Action Cable" do
    it "accepts only JSON whitespace around the object and preserves the text inside" do
      welcome = %({"type":"welcome"})
      padded = " " * 300 + "\t#{welcome}\r\n"
      decode([padded]).map(&.kind).should eq(["welcome"])
      decode(["\r\n#{welcome}", "#{welcome}\n"]).map(&.kind).should eq(["welcome", "welcome"])
      disconnect = %( {"type":"disconnect","reason":"  later  "}\n)
      decode([disconnect]).first.note.should eq("  later  ")
      decode(["\t \r\n", "\v#{welcome}", "#{welcome}\f", "#{welcome}#{RS}"]).should be_empty
    end

    # The channel and the action are both buried a layer down, inside JSON *strings* — which
    # is the whole reason the raw frame is unreadable and this pane is worth having.
    it "lifts the channel and action out of the nested JSON strings" do
      fs = decode([
        {"command" => "subscribe", "identifier" => %({"channel":"ChatChannel","room":"1"})}.to_json,
        {"command" => "message", "identifier" => %({"channel":"ChatChannel"}),
         "data" => %({"action":"speak","message":"hi"})}.to_json,
      ])
      fs[0].protocol.should eq("action_cable")
      fs[0].kind.should eq("subscribe")
      fs[0].name.should eq("ChatChannel")
      # The identifier's OTHER params stay visible: the room id in it is what an IDOR test moves.
      fs[0].payload.should eq(%({"channel":"ChatChannel","room":"1"}))
      fs[1].name.should eq("ChatChannel#speak")
      fs[1].payload.not_nil!.should contain(%("action":"speak"))
    end

    it "reads the server's lifecycle frames and broadcasts" do
      fs = decode([
        %({"type":"welcome"}),
        %({"type":"confirm_subscription","identifier":"{\\"channel\\":\\"ChatChannel\\"}"}),
        %({"identifier":"{\\"channel\\":\\"ChatChannel\\"}","message":{"body":"hi"}}),
      ])
      fs.map(&.kind).should eq(["welcome", "confirm_subscription", "broadcast"])
      fs[2].name.should eq("ChatChannel")
      fs[2].payload.not_nil!.should contain(%("body":"hi"))
    end

    # graphql-transport-ws spells its keepalive `{"type":"ping"}` too, so that shape may not
    # enable this decoder — a real Action Cable ping always carries its timestamp.
    it "does not claim a socket whose only match is a bare ping" do
      decode([%({"type":"ping"}), %({"id":"1","type":"next","payload":{}})]).should be_empty
      decode([%({"type":"ping","message":1699000000})]).map(&.kind).should eq(["ping"])
    end

    # `identifier` + `message` is a GENERIC pair, unlike `command` + `identifier` which only
    # this protocol spells that way — so a broadcast is evidence of Action Cable only when the
    # identifier really is the stringified JSON naming a channel.
    it "does not let a bare identifier+message pair open the pane" do
      decode([%({"identifier":"abc","message":"hello"}),
              %({"identifier":"abc","message":"world"})]).should be_empty
      # …the same frame IS decoded once a real Action Cable frame has opened the decoder.
      fs = decode([%({"type":"welcome"}), %({"identifier":"abc","message":"hello"})])
      fs.map(&.kind).should eq(["welcome", "broadcast"])
    end

    it "does not claim an unrelated JSON protocol" do
      decode([%({"type":"search","query":"shoes"}), %({"jsonrpc":"2.0","method":"x"})]).should be_empty
    end
  end

  # `JSON.parse` refused a whole frame over one number past Int64 (a uint64 id in the data) or
  # one unpaired surrogate escape (a cut emoji), so it fell back to raw. What a decoder shows
  # as JSON keeps the wire's digits: never quoted, never respelled as a Float.
  describe "numbers past Int64 and unpaired surrogates" do
    big = "18446744073709551615"

    it "keeps a Socket.IO event and ack, digits as sent" do
      fs = decode([%(42["msg",{"id":#{big},"f":1.0e2}]), %(4312[#{big}])])
      fs.map(&.kind).should eq(["event", "ack"])
      fs[0].name.should eq("msg")
      fs[0].payload.should eq(%([{"id":#{big},"f":1.0e2}]))
      fs[1].payload.should eq(%([#{big}]))
    end

    it "keeps a SignalR hub record, digits as sent" do
      fs = decode([%({"type":1,"invocationId":"0","target":"Send","arguments":[#{big},1.0e2]}) + RS +
                   %({"type":3,"invocationId":"0","result":{"n":#{big}}}) + RS])
      fs.map(&.kind).should eq(["invocation", "completion"])
      fs[0].payload.should eq(%([#{big},1.0e2]))
      fs[1].payload.should eq(%({"n":#{big}}))
    end

    it "keeps an Action Cable broadcast, digits as sent" do
      ident = %({\\"channel\\":\\"ChatChannel\\"})
      fs = decode([%({"identifier":"#{ident}","message":{"id":#{big}}})])
      fs[0].kind.should eq("broadcast")
      fs[0].name.should eq("ChatChannel")
      fs[0].payload.not_nil!.should contain(%(message: {"id":#{big}}))
    end

    it "keeps a SockJS batch carrying an unpaired surrogate escape" do
      fs = WP::SockJs.decode(%(a["cut \\ud83d"]).to_slice).not_nil!
      fs[0].payload.should eq("cut �")
    end

    # A number past Int64 is not a string: where a decoder needs a JSON string, it reads one
    # exactly as it reads an ordinary number, never as text the wire did not carry.
    it "does not take a number past Int64 for a SockJS string" do
      [%(a[#{big}]), %(m#{big})].each do |f|
        WP::SockJs.decode(f.to_slice).should eq(WP::SockJs.decode(f.sub(big, "5").to_slice))
        WP::SockJs.decode(f.to_slice).should be_nil
      end
      WP::SockJs.decode(%(c[3000,#{big}]).to_slice).should eq(WP::SockJs.decode(%(c[3000,5]).to_slice))
      WP::SockJs.decode(%(c[#{big},"x"]).to_slice).should be_nil # not an Int64 close code
    end

    it "does not take a number past Int64 for a Socket.IO sid" do
      sio = WP::SocketIo.decode(%(0{"sid":#{big},"pingInterval":1}).to_slice).not_nil!
      sio[0].id.should be_nil
      sio[0].strong.should be_false
    end

    it "does not take a number past Int64 for an Action Cable channel" do
      cable = decode([%({"command":"subscribe","identifier":"{\\"channel\\":#{big}}"})])
      cable[0].name.should be_nil
      cable[0].name.should eq(decode([%({"command":"subscribe","identifier":"{\\"channel\\":5}"})])[0].name)
    end
  end

  describe "the transcript, as a whole" do
    # P7. gori's other WS lens (`GraphqlWs`) sniffs the PAYLOAD and never the negotiated name;
    # so does this one. The hint can switch a decoder on for a transcript that is all weak
    # frames, and it can never make a frame decode as something its bytes do not say.
    it "treats the negotiated subprotocol as a hint, never as the authority" do
      # A server echoing the wrong subprotocol costs a failed parse, not a wrong pane.
      decode([%({"type":"chat","text":"hello"})], ["actioncable-v1-json"]).should be_empty
      # …and a hinted decoder still yields to the framing the bytes actually carry.
      fs = decode([%(42["chat",{}])], ["v12.stomp"])
      fs.map(&.protocol).should eq(["socketio"])
    end

    it "reads the hint out of either handshake head" do
      req = "GET /cable HTTP/1.1\r\nHost: api.test\r\n" \
            "Sec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported\r\n\r\n"
      resp = "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n"
      WP.subprotocols(req.to_slice, resp.to_slice).should eq(["actioncable-v1-json", "actioncable-unsupported"])
      WP.subprotocols(nil, resp.to_slice).should eq(["actioncable-v1-json"])
      WP.subprotocols(nil, nil).should be_empty
    end

    # gori's own prose ABOUT a socket — the handshake advisory, the ping-flood marker — is a
    # diagnostic, not traffic. Decoding one would report gori's diagnostics as the
    # application's, the same rule every repeater-seed reader follows.
    it "never decodes a notice row or a binary frame" do
      msgs = [frame(%(42["chat",{}])),
              frame(Gori::Proxy::WS::NOTICE_PREFIX + %(42["notice",{}]), "in"),
              frame(%(42["binary",{}]), "out", 2)]
      WP.from_messages(msgs).map(&.index).should eq([1])
    end

    it "leaves a GraphQL-over-WebSocket transcript to its own decoder" do
      decode([%({"type":"connection_init","payload":{}}),
              %({"id":"1","type":"subscribe","payload":{"query":"subscription { x }"}}),
              %({"type":"ping"})]).should be_empty
    end

    # The chip has to name the FRAMING an operator is working in. A SockJS transcript's
    # wrapper is not it — and counting frames gets that backwards, because a session that
    # opened, heartbeat and closed spends more frames on the shim than on its traffic.
    it "names itself after the protocol carried, never after the wrapper" do
      fs = decode(["o", sockjs(%(42["a",{}])), sockjs(%(42["b",{}])), "h"])
      WP.primary(fs).should eq("socketio")
      WP.protocols(fs).should eq(["socketio", "sockjs"])
      WP.summary(fs).should eq("4 frames · Socket.IO + SockJS · a, b")

      outnumbered = decode(["o", "h", "h",
                            sockjs("SEND\ndestination:/app/chat\n\n" + NUL),
                            %(c[3000,"bye"])])
      outnumbered.count(&.protocol.==("sockjs")).should eq(4) # the wrapper has the majority…
      WP.primary(outnumbered).should eq("stomp")              # …and still does not name the pane
    end

    it "names the wrapper only when there is nothing inside it to name" do
      fs = decode(["o", sockjs("just some text"), "h", %(c[3000,"bye"])])
      WP.primary(fs).should eq("sockjs")
    end

    # A cap that just stops reads as "the frame ended here", which for a batching framing is
    # the same lie as reporting a filtered list as an empty one.
    it "says so in the pane when one frame carries more records than the cap decodes" do
      packed = String.build do |io|
        (WP::MAX_RECORDS + 5).times { |i| io << %({"type":1,"target":"m#{i}","arguments":[]}) << RS }
      end
      fs = decode([packed])
      fs.size.should eq(WP::MAX_RECORDS + 1)
      fs.last.kind.should eq("truncated")
      fs.last.note.should_not be_nil
    end

    # A cap that just stops reads as "the socket said nothing more" — and on a LIVE socket it
    # is worse, because the pane then sits on the oldest decoded frames while MESSAGES keeps
    # growing, with nothing on screen saying which it is.
    it "says so when the frame cap drops the rest of the transcript" do
      fs = WP.from_messages(Array.new(WP::MAX_FRAMES + 100) { frame(%(42["chat",{}])) })
      fs.size.should eq(WP::MAX_FRAMES + 1)
      fs.last.kind.should eq(WP::TRUNCATION_KIND)
      # …and the marker is not counted as one of the frames it is a note about, nor allowed to
      # perturb what the socket is reported to speak.
      WP.summary(fs).should start_with("#{WP::MAX_FRAMES} frames (cap reached) · Socket.IO")
      WP.protocols(fs).should eq(["socketio"])
      # An exact fit dropped nothing, so it claims nothing.
      exact = WP.from_messages(Array.new(WP::MAX_FRAMES) { frame(%(42["chat",{}])) })
      exact.size.should eq(WP::MAX_FRAMES)
      exact.last.kind.should eq("event")
    end

    it "only reports a transcript overflow when a decoded row would be omitted" do
      event = frame(%(42["chat",{}]))
      msgs = Array.new(WP::MAX_FRAMES, event)
      msgs << frame("binary", "out", 2) << frame(Gori::Proxy::WS::NOTICE_PREFIX + "note", "in")
      msgs << frame("") << frame("ordinary text")
      WP.from_messages(msgs).last.kind.should eq("event")
      WP.from_messages(msgs << event).last.kind.should eq("truncated")
    end

    it "keeps a tied primary protocol stable across the transcript cap" do
      ping = %({"type":6}) + RS
      msgs = Array.new(WP::MAX_FRAMES // 2) { frame(ping) }
      msgs.concat(Array.new(WP::MAX_FRAMES // 2) { frame(%(42["hi"])) })
      exact = WP.from_messages(msgs)
      WP.primary(exact).should eq("signalr")
      capped = WP.from_messages(msgs << frame(ping))
      WP.primary(capped).should eq(WP.primary(exact))
      WP.summary(capped).should eq("#{WP::MAX_FRAMES} frames (cap reached) · SignalR + Socket.IO · hi")
    end

    it "reports overflow inside the final message exactly once" do
      ping = %({"type":6}) + RS
      msgs = Array.new(WP::MAX_FRAMES - 1) { frame(ping) }
      fs = WP.from_messages(msgs << frame(ping * 2))
      fs.size.should eq(WP::MAX_FRAMES + 1)
      fs.last(2).map(&.kind).should eq(["ping", "truncated"])
    end

    it "skips a frame past the size cap rather than parsing it" do
      big = %(42["chat",") + ("x" * (WP::MAX_FRAME + 1)) + %("])
      decode([big, %(42["small",{}])]).map(&.name).should eq(["small"])
    end
  end
end
