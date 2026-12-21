require "base64"
require "./frame"

module Gori
  module WsProto
    # MQTT control packets carried in binary WebSocket messages (RFC 6455 / MQTT §6).
    # A valid CONNECT identifies the transcript; other packet shapes need that evidence or
    # a `mqtt` subprotocol hint because their short fixed headers are easy to collide with.
    module Mqtt
      extend self

      NAME  = "mqtt"
      LABEL = "MQTT"

      KINDS = ["", "CONNECT", "CONNACK", "PUBLISH", "PUBACK", "PUBREC", "PUBREL",
               "PUBCOMP", "SUBSCRIBE", "SUBACK", "UNSUBSCRIBE", "UNSUBACK",
               "PINGREQ", "PINGRESP", "DISCONNECT", "AUTH"]

      def hinted?(sub : String) : Bool
        sub == "mqtt" || sub == "mqttv3.1" || sub == "mqttv3.1.1" || sub == "mqttv5"
      end

      def decode(payload : Bytes, *, version5 : Bool = false) : Array(Decoded)?
        decoded = [] of Decoded
        pos = 0
        records = 0
        while pos < payload.size && records < MAX_RECORDS
          record, pos = packet_at(payload, pos, version5) || return tail(decoded)
          decoded << record
          records += 1
        end
        decoded << WsProto.truncated if framed_extra?(payload, pos)
        decoded.empty? ? nil : decoded
      rescue
        nil
      end

      private def packet_at(payload : Bytes, pos : Int32, version5 : Bool) : {Decoded, Int32}?
        header = payload[pos]
        type = (header >> 4).to_i
        flags = header & 0x0f
        return nil unless valid_flags?(type, flags)
        length, start = remaining(payload, pos + 1) || return nil
        return nil if length > payload.size - start
        record = packet(type, flags, payload[start, length], version5) || return nil
        {record, start + length}
      end

      private def framed_extra?(payload : Bytes, pos : Int32) : Bool
        return false if pos >= payload.size
        header = payload[pos]
        return false unless valid_flags?((header >> 4).to_i, header & 0x0f)
        extra = remaining(payload, pos + 1) || return false
        extra[0] <= payload.size - extra[1]
      end

      private def tail(decoded : Array(Decoded)) : Array(Decoded)?
        return nil if decoded.empty?
        decoded << WsProto.unreadable
      end

      def version5_connect?(payload : Bytes) : Bool
        return false if payload.empty? || (payload[0] >> 4) != 1
        decode(payload).try(&.any? { |r| r.kind == "CONNECT" && r.note == "v5" }) || false
      end

      private def valid_flags?(type : Int32, flags : UInt8) : Bool
        return false unless (1..15).includes?(type)
        return (flags & 0x06) != 0x06 if type == 3 # QoS 3 is reserved
        flags == ((type == 6 || type == 8 || type == 10) ? 2 : 0)
      end

      private def remaining(bytes : Bytes, pos : Int32) : {Int32, Int32}?
        value = 0
        4.times do |i|
          return nil if pos >= bytes.size
          b = bytes[pos]
          pos += 1
          value |= (b & 0x7f).to_i << (7 * i)
          return {value, pos} if (b & 0x80) == 0
        end
        nil
      end

      private def packet(type : Int32, flags : UInt8, body : Bytes, version5 : Bool) : Decoded?
        case type
        when 1                        then connect(body)
        when 3                        then publish(flags, body, version5)
        when 4, 5, 6, 7, 8, 9, 10, 11 then acknowledged(type, body, version5)
        when 2
          return nil if body.size < 2
          Decoded.new(kind: "CONNACK", note: "reason=#{body[1]}", strong: false)
        when 12, 13
          return nil unless body.empty?
          Decoded.new(kind: KINDS[type], strong: false)
        else
          Decoded.new(kind: KINDS[type], payload: binary(body), strong: false)
        end
      end

      private def acknowledged(type : Int32, body : Bytes, version5 : Bool) : Decoded?
        return nil if body.size < 2
        id = ((body[0].to_i << 8) | body[1].to_i).to_s
        pos = 2
        if version5 && (type == 8 || type == 10)
          length, start = remaining(body, pos) || return nil
          return nil if length > body.size - start
          pos = start + length
        end
        name = (type == 8 || type == 10) ? topic(body, pos).try(&.[0]) : nil
        Decoded.new(kind: KINDS[type], name: name, id: id, strong: false)
      end

      private def connect(body : Bytes) : Decoded?
        level, pos = connect_header(body) || return nil
        client, _ = topic(body, pos) || return nil
        Decoded.new(kind: "CONNECT", name: client, note: "v#{level}")
      end

      private def connect_header(body : Bytes) : {UInt8, Int32}?
        proto, pos = topic(body, 0) || return nil
        return nil unless proto == "MQTT" || proto == "MQIsdp"
        return nil if pos + 4 > body.size
        level = body[pos]
        return nil unless valid_level?(proto, level)
        flags = body[pos + 1]
        return nil if (flags & 1) != 0
        pos += 4 # level, flags, keepalive
        pos = skip_properties(body, pos) || return nil if level == 5
        {level, pos}
      end

      private def valid_level?(proto : String, level : UInt8) : Bool
        (proto == "MQIsdp" && level == 3) || (proto == "MQTT" && (level == 4 || level == 5))
      end

      private def skip_properties(body : Bytes, pos : Int32) : Int32?
        length, start = remaining(body, pos) || return nil
        return nil if length > body.size - start
        start + length
      end

      private def publish(flags : UInt8, body : Bytes, version5 : Bool) : Decoded?
        name, pos = topic(body, 0) || return nil
        qos = (flags >> 1) & 3
        id = nil.as(String?)
        if qos > 0
          return nil if pos + 2 > body.size
          id = ((body[pos].to_i << 8) | body[pos + 1].to_i).to_s
          pos += 2
        end
        if version5
          pos = skip_properties(body, pos) || return nil
        end
        Decoded.new(kind: "PUBLISH", name: name, id: id,
          note: "qos=#{qos}#{(flags & 1) != 0 ? " retain" : ""}", payload: binary(body[pos..]),
          strong: false)
      end

      private def topic(bytes : Bytes, pos : Int32) : {String, Int32}?
        return nil if pos + 2 > bytes.size
        size = (bytes[pos].to_i << 8) | bytes[pos + 1].to_i
        pos += 2
        return nil if size > bytes.size - pos
        value = String.new(bytes[pos, size])
        return nil unless value.valid_encoding?
        {value, pos + size}
      end

      private def binary(bytes : Bytes) : String?
        return nil if bytes.empty?
        str = String.new(bytes)
        return str if str.valid_encoding? && bytes.all? { |b| b >= 0x20 && b != 0x7f }
        %({"$bin":"#{Base64.strict_encode(bytes)}"})
      end
    end
  end
end
