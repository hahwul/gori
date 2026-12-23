require "base64"
require "../ascii_bytes"
require "../raw_json"
require "./frame"

module Gori
  module WsProto
    # Phoenix's JSON serializers (v1 object / v2 five-element array) and v2 binary
    # serializer. Binary push headers differ by direction: only client pushes carry ref.
    # This is a projection; opaque binary payloads are explicitly labelled as base64.
    module Phoenix
      extend self

      NAME         = "phoenix"
      LABEL        = "Phoenix Channels"
      TOPIC_NEEDLE = "\"topic\"".to_slice

      # Phoenix selects its serializer with the URL's vsn parameter, not an RFC 6455
      # subprotocol. Lifecycle frames earn the binary reader; there is no invented hint.
      def hinted?(sub : String) : Bool
        false
      end

      def decode(payload : Bytes, opcode : Int32, direction : String) : Array(Decoded)?
        return nil unless opcode.in?(1, 2)
        return nil if payload.empty? || payload.size > MAX_FRAME
        d = opcode == 1 ? json(payload) : binary(payload, direction)
        d ? [d] : nil
      rescue
        nil
      end

      private def json(payload : Bytes) : Decoded?
        raw = json_text(payload) || return nil
        if raw.starts_with?('[')
          a = RawJson.elements(raw) || return nil
          return nil unless a.size == 5 && reference?(a[0]) && reference?(a[1])
          decoded_record(a[2], a[3], a[4], reference(a[1]), reference(a[0]))
        else
          h = RawJson.members(raw).try(&.to_h) || return nil
          ref = h["ref"]? || return nil
          return nil unless reference?(ref)
          decoded_record(h["topic"]?, h["event"]?, h["payload"]?, reference(ref), nil)
        end
      end

      private def json_text(payload : Bytes) : String?
        first = payload.index { |b| !b.in?(9_u8, 10_u8, 13_u8, 32_u8) } || return nil
        return nil unless payload[first].in?('['.ord, '{'.ord)
        last = payload.rindex { |b| !b.in?(9_u8, 10_u8, 13_u8, 32_u8) } || return nil
        if payload[first] == '{'.ord
          return nil unless payload[last] == '}'.ord && AsciiBytes.contains_ci?(payload, TOPIC_NEEDLE)
        else
          return nil unless payload[last] == ']'.ord
        end
        raw = String.new(payload[first..last]).scrub
        RawJson.tolerant(raw) if RawJson.valid?(raw)
      end

      private def decoded_record(topic : String?, event : String?, payload : String?,
                                 ref : String?, join_ref : String?) : Decoded?
        topic = RawJson.string?(topic) || return nil
        event = RawJson.string?(event) || return nil
        return nil if topic.empty? || event.empty? || !payload || !payload.starts_with?('{')
        note = join_ref.try { |r| "join_ref=#{r}" }
        if event == "phx_reply"
          status = RawJson.member(payload, "status").try(&.as_s?)
          note = [note, status.try { |s| "status=#{s}" }].compact.join(" · ").presence
        end
        Decoded.new(kind: event, name: topic, id: ref, note: note, payload: payload)
      end

      private def reference?(raw : String) : Bool
        raw == "null" || !RawJson.string?(raw).nil? || !!raw.to_u64?
      end

      private def reference(raw : String) : String?
        raw == "null" ? nil : RawJson.string?(raw) || raw
      end

      private def binary(bytes : Bytes, direction : String) : Decoded?
        return nil unless direction.in?("out", "in")
        kind = bytes[0]
        # Client: [0, join_ref_size, ref_size, topic_size, event_size, ...]
        # Server: [0, join_ref_size, topic_size, event_size, ...] (push),
        #         [1, join_ref_size, ref_size, topic_size, status_size, ...] (reply),
        #         [2, topic_size, event_size, ...] (broadcast).
        count = binary_fields(kind, direction) || return nil
        return nil if bytes.size < count + 1
        pos = count + 1
        fields = [] of String
        count.times do |i|
          size = bytes[i + 1].to_i
          return nil if size > bytes.size - pos
          field = String.new(bytes[pos, size])
          return nil unless field.valid_encoding?
          fields << field
          pos += size
        end
        binary_record(kind, direction, fields, bytes[pos..])
      end

      private def binary_fields(kind : UInt8, direction : String) : Int32?
        return kind == 0 ? 4 : nil if direction == "out"
        case kind
        when 0 then 3
        when 1 then 4
        when 2 then 2
        end
      end

      private def binary_record(kind : UInt8, direction : String,
                                fields : Array(String), payload : Bytes) : Decoded?
        join_ref = kind == 2 ? nil : fields.shift.presence
        ref = (direction == "out" || kind == 1) ? fields.shift.presence : nil
        topic, event = fields
        return nil if topic.empty? || event.empty?
        note = join_ref.try { |r| "join_ref=#{r}" }
        if kind == 1
          note = [note, "status=#{event}"].compact.join(" · ")
          event = "phx_reply"
        end
        note = [note, "binary (base64)"].compact.join(" · ")
        Decoded.new(kind: event, name: topic, id: ref, note: note,
          payload: %({"$bin":#{Base64.strict_encode(payload).to_json}}),
          strong: event.in?("phx_join", "phx_reply", "phx_leave", "phx_close", "phx_error"))
      end
    end
  end
end
