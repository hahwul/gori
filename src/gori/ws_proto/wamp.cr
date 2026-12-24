require "../msgpack"
require "../raw_json"
require "./frame"

module Gori
  module WsProto
    # WAMP v2's basic profile plus authentication and call cancellation. JSON and
    # MessagePack share one schema reader. Numeric arrays are weak evidence: a HELLO /
    # WELCOME roles dictionary or a negotiated serializer earns the transcript decoder.
    module Wamp
      extend self

      NAME           = "wamp"
      LABEL          = "WAMP"
      MAX_JSON_BYTES = 2 * MAX_FRAME
      MAX_ID         = 9_007_199_254_740_992_i64

      # kind, required field types after the code (s=string, i=id, d=dict,
      # t=request type), name position, id position, optional arguments allowed.
      SCHEMAS = {
         1 => {"HELLO", "sd", 1, -1, false},
         2 => {"WELCOME", "id", -1, 1, false},
         3 => {"ABORT", "ds", 2, -1, true},
         4 => {"CHALLENGE", "sd", 1, -1, false},
         5 => {"AUTHENTICATE", "sd", -1, -1, false},
         6 => {"GOODBYE", "ds", 2, -1, false},
         8 => {"ERROR", "tids", 4, 2, true},
        16 => {"PUBLISH", "ids", 3, 1, true},
        17 => {"PUBLISHED", "ii", -1, 1, false},
        32 => {"SUBSCRIBE", "ids", 3, 1, false},
        33 => {"SUBSCRIBED", "ii", -1, 1, false},
        34 => {"UNSUBSCRIBE", "ii", -1, 1, false},
        35 => {"UNSUBSCRIBED", "i", -1, 1, false},
        36 => {"EVENT", "iid", -1, 1, true},
        48 => {"CALL", "ids", 3, 1, true},
        49 => {"CANCEL", "id", -1, 1, false},
        50 => {"RESULT", "id", -1, 1, true},
        64 => {"REGISTER", "ids", 3, 1, false},
        65 => {"REGISTERED", "ii", -1, 1, false},
        66 => {"UNREGISTER", "ii", -1, 1, false},
        67 => {"UNREGISTERED", "i", -1, 1, false},
        68 => {"INVOCATION", "iid", -1, 1, true},
        69 => {"INTERRUPT", "id", -1, 1, false},
        70 => {"YIELD", "id", -1, 1, true},
      }
      REQUEST_TYPES = {16, 32, 34, 48, 64, 66, 68}
      ROLE_NAMES    = {"caller", "callee", "publisher", "subscriber", "dealer", "broker"}

      def hinted?(sub : String) : Bool
        sub == "wamp.2.json" || sub == "wamp.2.msgpack"
      end

      def decode(payload : Bytes, opcode : Int32) : Array(Decoded)?
        return nil unless opcode.in?(1, 2)
        return nil if payload.empty? || payload.size > MAX_FRAME
        tags = [] of UInt8
        raw = opcode == 1 ? json_text(payload) : messagepack(payload, tags)
        raw = raw || return nil
        d = decoded_record(raw, opcode == 2 ? tags : nil) || return nil
        [d]
      rescue
        nil
      end

      private def decoded_record(raw : String, tags : Array(UInt8)?) : Decoded?
        a = RawJson.elements(raw) || return nil
        type = a[0]?.try(&.to_i?) || return nil
        kind, signature, name_at, id_at, arguments = SCHEMAS[type]? || return nil
        return nil unless shape?(a, signature, arguments)
        return nil if tags && !wire_shape?(tags, signature)
        Decoded.new(kind: kind, name: name_at < 0 ? routed_name(type, a) : RawJson.string?(a[name_at]),
          id: id_at < 0 ? nil : a[id_at], note: note(type, a),
          payload: "[#{a[1..].join(',')}]", strong: established?(type, a))
      end

      private def json_text(payload : Bytes) : String?
        first = payload.index { |b| !b.in?(9_u8, 10_u8, 13_u8, 32_u8) } || return nil
        return nil unless payload[first] == '['.ord
        code = (first + 1...payload.size).find { |i| !payload[i].in?(9_u8, 10_u8, 13_u8, 32_u8) } || return nil
        return nil unless (0x31..0x39).includes?(payload[code])
        last = payload.rindex { |b| !b.in?(9_u8, 10_u8, 13_u8, 32_u8) } || return nil
        return nil unless payload[last] == ']'.ord
        raw = String.new(payload).scrub
        RawJson.tolerant(raw) if RawJson.valid?(raw)
      end

      private def messagepack(payload : Bytes, tags : Array(UInt8)) : String?
        first = payload[0]
        return nil unless (0x92..0x9f).includes?(first) || first.in?(0xdc, 0xdd)
        r = Msgpack.render(payload, max_json_bytes: MAX_JSON_BYTES, root_tags: tags)
        r.complete && r.json.bytesize <= MAX_JSON_BYTES ? r.json : nil
      end

      # JSON wrappers for bin/ext are objects in the projection, but they are not WAMP
      # dictionaries on the wire. Check required fields and optional argument containers
      # against their original MessagePack tags before accepting the projected schema.
      private def wire_shape?(tags : Array(UInt8), signature : String) : Bool
        return false unless wire_type?(tags[0], 'i')
        signature.each_char_with_index do |type, i|
          return false unless wire_type?(tags[i + 1], type)
        end
        required = signature.size + 1
        return false if tags.size > required && !wire_type?(tags[required], 'a')
        return false if tags.size > required + 1 && !wire_type?(tags[required + 1], 'd')
        true
      end

      private def wire_type?(tag : UInt8, type : Char) : Bool
        case type
        when 's'      then (0xa0..0xbf).includes?(tag) || tag.in?(0xd9, 0xda, 0xdb)
        when 'd'      then (0x80..0x8f).includes?(tag) || tag.in?(0xde, 0xdf)
        when 'a'      then (0x90..0x9f).includes?(tag) || tag.in?(0xdc, 0xdd)
        when 'i', 't' then tag <= 0x7f || tag.in?(0xcc, 0xcd, 0xce, 0xcf, 0xd0, 0xd1, 0xd2, 0xd3)
        else               false
        end
      end

      private def shape?(a : Array(String), signature : String, arguments : Bool) : Bool
        required = signature.size + 1
        return false if a.size < required || a.size > required + (arguments ? 2 : 0)
        signature.each_char_with_index do |type, i|
          return false unless field?(a[i + 1], type)
        end
        return false if a.size > required && !a[required].starts_with?('[')
        return false if a.size > required + 1 && !a[required + 1].starts_with?('{')
        true
      end

      private def field?(raw : String, type : Char) : Bool
        case type
        when 's' then !RawJson.string?(raw).nil?
        when 'd' then raw.starts_with?('{')
        when 'i' then raw.to_i64?.try { |id| id > 0 && id <= MAX_ID } || false
        when 't' then REQUEST_TYPES.includes?(raw.to_i?)
        else          false
        end
      end

      private def established?(type : Int32, a : Array(String)) : Bool
        return false unless type == 1 || type == 2
        raw = RawJson.members(a[2]).try(&.to_h).try(&.["roles"]?) || return false
        roles = RawJson.members(raw) || return false
        roles.any? { |role, _| ROLE_NAMES.includes?(role) } &&
          roles.all? { |_, value| value.starts_with?('{') }
      end

      private def routed_name(type : Int32, a : Array(String)) : String?
        key = case type
              when 36 then "topic"
              when 68 then "procedure"
              else         return nil
              end
        RawJson.member(a[3], key).try(&.as_s?)
      end

      private def note(type : Int32, a : Array(String)) : String?
        case type
        when 8          then "request_type=#{SCHEMAS[a[1].to_i][0]}"
        when 17, 36     then "publication=#{a[2]}"
        when 33, 34     then "subscription=#{a[2]}"
        when 65, 66, 68 then "registration=#{a[2]}"
        end
      end
    end
  end
end
