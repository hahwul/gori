require "../msgpack"
require "../raw_json"
require "./frame"

module Gori
  module WsProto
    # SignalR's binary hub protocol: a base-128 length followed by one MessagePack array.
    # This is a display projection; the WebSocket message remains byte-exact in MESSAGES.
    module SignalRMessagePack
      extend self

      MAX_JSON_BYTES = 128 * 1024

      def decode(payload : Bytes) : Array(Decoded)?
        decoded = [] of Decoded
        pos = 0
        records = 0
        while pos < payload.size && records < MAX_RECORDS
          record, pos = record_at(payload, pos) || return tail(decoded)
          decoded << record
          records += 1
        end
        decoded << WsProto.truncated if framed_extra?(payload, pos)
        decoded.any? { |r| r.kind != "unreadable" && r.kind != TRUNCATION_KIND } ? decoded : nil
      rescue
        nil
      end

      private def record_at(payload : Bytes, pos : Int32) : {Decoded, Int32}?
        length, start = length_at(payload, pos) || return nil
        return nil if length == 0 || length > payload.size - start
        first = payload[start]
        return nil unless (0x91..0x9f).includes?(first) || first == 0xdc || first == 0xdd
        raw = Gori::Msgpack.render(payload[start, length], max_json_bytes: MAX_JSON_BYTES)
        record = raw.complete && raw.json.bytesize <= MAX_JSON_BYTES ? hub_record(raw.json) || WsProto.unreadable : WsProto.unreadable
        {record, start + length}
      end

      private def framed_extra?(payload : Bytes, pos : Int32) : Bool
        return false if pos >= payload.size
        extra = length_at(payload, pos) || return false
        extra[0] > 0 && extra[0] <= payload.size - extra[1]
      end

      private def tail(decoded : Array(Decoded)) : Array(Decoded)?
        return nil if decoded.empty?
        decoded << WsProto.unreadable
      end

      # SignalR limits the varint to five bytes and 2 GiB. Check remaining bytes before
      # slicing, including when a hostile frame ends in a continuation byte.
      private def length_at(bytes : Bytes, pos : Int32) : {Int32, Int32}?
        length = 0_u64
        5.times do |i|
          return nil if pos >= bytes.size
          b = bytes[pos]
          pos += 1
          return nil if i == 4 && (b & 0xf8) != 0
          length |= ((b & 0x7f).to_u64 << (7 * i))
          return {length.to_i32, pos} if (b & 0x80) == 0
        end
        nil
      end

      private def hub_record(raw : String) : Decoded?
        a = RawJson.elements(raw) || return nil
        type = a[0]?.try(&.to_i?) || return nil
        case type
        when 1, 4 then invocation(type, a)
        when 2    then stream_item(a)
        when 3    then completion(a)
        when 5    then cancel(a)
        when 6
          return nil unless a.size == 1
          Decoded.new(kind: "ping", strong: false)
        when 7
          Decoded.new(kind: "close", note: RawJson.string?(a[1]?),
            payload: a[2]?, strong: false)
        when 8, 9 then sequence(type, a)
        end
      end

      private def invocation(type : Int32, a : Array(String)) : Decoded?
        return nil unless a.size >= 5 && headers?(a[1]?) && array?(a[4]?)
        target = RawJson.string?(a[3]?) || return nil
        Decoded.new(kind: type == 1 ? "invocation" : "stream_invocation", name: target,
          id: RawJson.string?(a[2]?), payload: a[4]?, note: stream_ids(a[5]?))
      end

      private def stream_item(a : Array(String)) : Decoded?
        return nil unless a.size >= 4 && headers?(a[1]?)
        Decoded.new(kind: "stream_item", id: RawJson.string?(a[2]?), payload: a[3]?, strong: false)
      end

      private def completion(a : Array(String)) : Decoded?
        return nil unless a.size >= 4 && headers?(a[1]?)
        kind = a[3].to_i?
        return nil unless kind && (1..3).includes?(kind)
        Decoded.new(kind: "completion", id: RawJson.string?(a[2]?),
          note: kind == 1 ? RawJson.string?(a[4]?) : nil,
          payload: kind == 3 ? a[4]? : nil, strong: false)
      end

      private def cancel(a : Array(String)) : Decoded?
        return nil unless a.size >= 3 && headers?(a[1]?)
        Decoded.new(kind: "cancel_invocation", id: RawJson.string?(a[2]?), strong: false)
      end

      private def sequence(type : Int32, a : Array(String)) : Decoded?
        return nil unless a.size >= 2 && a[1].to_i64?
        Decoded.new(kind: type == 8 ? "ack" : "sequence", id: a[1], strong: false)
      end

      private def headers?(raw : String?) : Bool
        !!(raw && RawJson.members(raw))
      end

      private def array?(raw : String?) : Bool
        !!(raw && RawJson.elements(raw))
      end

      private def stream_ids(raw : String?) : String?
        ids = raw.try { |x| RawJson.elements(x) } || return nil
        return nil if ids.empty?
        "streams=#{ids.compact_map { |x| RawJson.string?(x) }.join(",")}"
      end
    end
  end
end
