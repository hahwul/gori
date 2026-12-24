require "json"
require "base64"

module Gori
  # Schema-less protobuf wire-format decoder. A pure byte parser over a `Bytes`
  # slice (no I/O): every field carries its number and wire type, length-delimited
  # fields are probed as nested messages when the bytes parse cleanly, and
  # varints / fixed32 / fixed64 render as numbers. Companion to the gRPC framer
  # in `proxy/h2/grpc.cr` — framing splits the length-prefixed messages; this
  # decodes each message body.
  #
  # Ambiguity is normal without a `.proto`. A length-delimited field that parses
  # as both a nested message and a valid UTF-8 string reports **both** (and
  # always the raw bytes) rather than picking a winner. Guessing is the failure
  # class this decoder is written to avoid.
  #
  # Never raises on hostile / truncated input (P7): partial fields are returned
  # with `complete: false`. Recursion and field counts are bounded.
  module Protobuf
    extend self

    # Nesting ceiling. Hostile input is the normal case for a proxy; a crafted
    # length-delimited chain must not blow the fiber stack.
    MAX_DEPTH = 32

    # Per-message field ceiling so a pathological stream of tiny tags can't
    # allocate unbounded Field arrays. Far above any realistic message.
    MAX_FIELDS = 100_000

    # And for one decode, its nested messages included: MAX_FIELDS alone let 4 MB of siblings
    # become 330 MB of fields.
    MAX_TOTAL_FIELDS = 500_000

    # A tag's field-number half must fit here. UInt32::MAX rather than the spec's 2^29-1
    # because the job is the P7 contract, not conformance: past this the `to_u32` that turns
    # a tag into a field number RAISES, which is the one thing this module promises not to do.
    # A tag varint that wide is corrupt either way and takes the corrupt-tag exit.
    MAX_FIELD_NUMBER = UInt32::MAX.to_u64

    # Wire types from the protobuf encoding (https://protobuf.dev/programming-guides/encoding/).
    # Groups (3/4) are long-deprecated; we skip them rather than surface a tree.
    enum WireType : UInt8
      Varint          = 0
      Fixed64         = 1
      LengthDelimited = 2
      StartGroup      = 3
      EndGroup        = 4
      Fixed32         = 5
    end

    # One decoded message. `complete` is false when the input was truncated
    # mid-field, a length overran the buffer, an illegal wire type appeared, or
    # a bound was hit — partial `fields` are still returned so the operator sees
    # what decoded (P7: the octets stay reachable even when the parse can't).
    record Message, fields : Array(Field), complete : Bool do
      # JSON projection used by `gori run show --format json` (and anything else
      # that wants the same tree). Length-delimited fields emit every applicable
      # interpretation as sibling keys — never a single chosen type.
      #
      # `budget` bounds the output (see `JsonBudget`). Pass ONE budget for every message of a
      # body: a body split into many messages multiplies just as well as one deep message does.
      # Where it runs out, the remaining fields are left out and this message — and each one
      # enclosing it — says `"truncated": "max_bytes"`. `complete` stays a fact about the PARSE.
      def to_json(j : JSON::Builder, budget : JsonBudget = JsonBudget.new) : Nil
        j.object do
          j.field "complete", complete
          j.field "fields" do
            j.array do
              fields.each do |f|
                break unless f.to_json(j, budget)
              end
            end
          end
          j.field "truncated", "max_bytes" if budget.exhausted?
        end
      end
    end

    # The JSON projection's output ceiling, charged across a whole body. Every length-delimited
    # field is emitted as base64 AND (when valid UTF-8) as a string AND (when it parses) as a
    # nested message whose own fields do the same, down to MAX_DEPTH — so 2 MB of 33 nested
    # `0x0a <len>` fields rendered ~90 MB of JSON and allocated ~400 MiB per call, on every MCP
    # `get_flow` and `gori run show` of the flow. 8 MiB is the ceiling `Msgpack`/`Cbor` carry
    # for the same multiplication, and `Pretty::MAX_OUT_PRETTY`.
    class JsonBudget
      def initialize(@left : Int64 = MAX_JSON_BYTES.to_i64)
      end

      def exhausted? : Bool
        @left <= 0
      end

      # Spend `n` bytes if they fit. A charge that does not fit empties the budget, so every
      # caller after it — and every enclosing message — stops too.
      def spend?(n : Int64) : Bool
        if n > @left
          @left = 0
          return false
        end
        @left -= n
        true
      end
    end

    MAX_JSON_BYTES = 8 * 1024 * 1024

    # A field's JSON envelope (number, wire, size, the keys), charged once per field so a stream
    # of empty fields still spends the budget.
    FIELD_OVERHEAD = 64_i64

    # One field occurrence on the wire. Scalar fields set `uint` (and for
    # fixed32/fixed64, that value is the raw bits). Length-delimited fields set
    # `bytes` always, plus `string` when the payload is valid UTF-8, plus
    # `message` when the payload parses cleanly as a nested message — any
    # combination may be present together. `skipped` marks a deprecated group
    # whose interior was consumed but not decoded.
    record Field,
      number : UInt32,
      wire : WireType,
      uint : UInt64? = nil,
      bytes : Bytes? = nil,
      string : String? = nil,
      message : Message? = nil,
      skipped : Bool = false do
      # False, writing nothing, when this field does not fit in `budget`; the caller stops there.
      def to_json(j : JSON::Builder, budget : JsonBudget = JsonBudget.new) : Bool
        return false unless budget.spend?(json_cost)
        j.object do
          j.field "number", number.to_i64
          j.field "wire", wire_name
          if u = uint
            # JSON numbers are IEEE doubles; keep integers above 2^53-1 exact by
            # falling back to a decimal string (UInt64 can exceed Int64::MAX too).
            if u <= 9_007_199_254_740_991_u64 # 2^53 - 1
              j.field "uint", u.to_i64
            else
              j.field "uint", u.to_s
            end
          end
          if b = bytes
            j.field "bytes", Base64.strict_encode(b)
            j.field "size", b.size
          end
          j.field "string", string if string
          if m = message
            j.field "message" { m.to_json(j, budget) }
          end
          j.field "skipped", true if skipped
        end
        true
      end

      # What this field's OWN keys cost, nested message excluded (it charges itself): base64 is
      # 4/3 of the bytes, and a string escapes a control byte to six (`\u0001`).
      private def json_cost : Int64
        cost = FIELD_OVERHEAD
        bytes.try { |b| cost += (b.size.to_i64 + 2) // 3 * 4 }
        string.try { |str| cost += str.bytesize.to_i64 + str.each_byte.count { |c| c < 0x20 }.to_i64 * 5 }
        cost
      end

      # PUBLIC because the schema lens emits it too (`Protobuf::Lens.emit_json`): a field the
      # `.proto` does not declare, or one whose declaration the wire contradicts, is reported
      # by its WIRE type there — the one fact that is never in doubt.
      def wire_name : String
        case wire
        in .varint?           then "varint"
        in .fixed64?          then "fixed64"
        in .length_delimited? then "len"
        in .start_group?      then "group"
        in .end_group?        then "end_group"
        in .fixed32?          then "fixed32"
        end
      end
    end

    # One field's BYTE SPAN in the message it was read from — where its tag starts, where
    # its payload starts, and how far it runs. The decoder above answers "what does this
    # message say"; this answers "which octets said it", which is what re-encoding one field
    # while copying every other one VERBATIM needs (#828).
    #
    # `value` is the first byte past the tag varint and `body` the first byte of the payload
    # proper — the two differ only for a length-delimited field, where the length varint sits
    # between them. Splitting them is what lets a nested rebuild re-emit the ORIGINAL tag
    # bytes in front of a freshly measured length.
    record Span,
      number : UInt32,
      wire : WireType,
      start : Int32,
      value : Int32,
      body : Int32,
      size : Int32 do
      # First byte past this field.
      def finish : Int32
        start + size
      end

      def body_size : Int32
        finish - body
      end
    end

    # The spans of `data`'s TOP-LEVEL fields, in wire order, ONE PER `decode(data).fields`
    # entry and in the same order — the two walks stop on the same conditions (a truncated
    # varint, an over-reaching length, an illegal or lone end-group tag, the field ceiling),
    # so index `i` here is the field `i` there.
    #
    # It is a second loop over the same bytes rather than an offset on `Field` because the
    # decoder's record is the thing four surfaces serialize, and because the loop is the only
    # part that repeats: every reader it calls — `read_varint`, `skip_value`, `skip_group`,
    # and the same `MAX_FIELD_NUMBER` / `MAX_FIELDS` ceilings — is the decoder's own. The
    # 1:1 correspondence is specced against `decode` rather than asserted here.
    #
    # No nesting: a rebuild descends by calling this again on `data[span.body, span.body_size]`,
    # so the budget question the decoder answers with MAX_DEPTH is the caller's here.
    def field_spans(data : Bytes) : Array(Span)
      spans = [] of Span
      pos = 0
      while pos < data.size
        break if spans.size >= MAX_FIELDS
        start = pos
        tag, pos, ok = read_varint(data, pos)
        break unless ok
        break if (tag >> 3) > MAX_FIELD_NUMBER
        wt = WireType.from_value?((tag & 0x7).to_u8)
        break if wt.nil? || wt.end_group?
        number = (tag >> 3).to_u32
        value = pos
        body = pos
        case wt
        in .length_delimited?
          len_u, after, len_ok = read_varint(data, pos)
          break unless len_ok
          break if len_u > Int32::MAX.to_u64
          len = len_u.to_i32
          break if after.to_i64 + len.to_i64 > data.size
          body = after
          pos = after + len
        in .start_group?
          pos, ok = skip_group(data, pos, number)
          break unless ok
        in .varint?, .fixed64?, .fixed32?
          pos, ok = skip_value(data, pos, wt)
          break unless ok
        in .end_group?
          break # unreachable: rejected above, and `in` demands the arm
        end
        spans << Span.new(number, wt, start, value, body, pos - start)
      end
      spans
    end

    # Decode a protobuf message body. Empty input is a complete empty message.
    # Never raises.
    def decode(data : Bytes, *, max_depth : Int32 = MAX_DEPTH) : Message
      parse_message(data, 0, max_depth, Budget.new)
    end

    # True when `data` parses cleanly as a protobuf message: every byte is
    # consumed, no illegal wire type, no truncated field, depth/field bounds held.
    # Used as the nested-message probe for length-delimited fields — a clean parse
    # is necessary but not exclusive of a string interpretation of the same bytes.
    def message?(data : Bytes, *, max_depth : Int32 = MAX_DEPTH) : Bool
      m = parse_message(data, 0, max_depth, Budget.new)
      m.complete
    end

    # --- parser -------------------------------------------------------------

    # The fields one decode may still read. A class, for every level to share.
    private class Budget
      property left : Int32 = MAX_TOTAL_FIELDS
    end

    private def parse_message(data : Bytes, depth : Int32, max_depth : Int32, budget : Budget) : Message
      return Message.new([] of Field, false) if depth > max_depth
      fields = [] of Field
      pos = 0
      complete = true

      while pos < data.size
        if fields.size >= MAX_FIELDS || budget.left <= 0
          complete = false
          break
        end

        tag, pos, ok = read_varint(data, pos)
        unless ok
          complete = false
          break
        end
        # Range-checked BEFORE the conversion: a tag varint of 2^35 or more (six bytes of
        # `ff ff ff ff ff 1f` is enough) makes `to_u32` RAISE `OverflowError`, in a module
        # whose contract is "never raises on hostile / truncated input" — and it is reached
        # through the nested-message probe too, so the bytes need only sit inside a
        # length-delimited field. A field number that wide is not a legal protobuf tag anyway,
        # so it is corrupt input and takes the same exit every other corrupt tag does.
        wide = (tag >> 3) > MAX_FIELD_NUMBER
        wt = WireType.from_value?((tag & 0x7).to_u8)
        if wide || wt.nil?
          complete = false
          break
        end
        number = (tag >> 3).to_u32

        # Lone end-group at message level is not a clean message (groups must be
        # opened first). Hard-stop so a nested probe rejects the payload.
        if wt.end_group?
          complete = false
          break
        end

        budget.left -= 1
        field, pos, ok = read_field(data, pos, number, wt, depth, max_depth, budget)
        unless ok
          complete = false
          break
        end
        fields << field if field
      end

      Message.new(fields, complete)
    end

    # Read one field's payload after its tag. Returns {field?, new_pos, ok}.
    # `field` is nil only when ok is false (caller discards it).
    private def read_field(data : Bytes, pos : Int32, number : UInt32, wt : WireType,
                           depth : Int32, max_depth : Int32, budget : Budget) : {Field?, Int32, Bool}
      case wt
      in .varint?
        value, pos, ok = read_varint(data, pos)
        return {nil, pos, false} unless ok
        {Field.new(number, wt, uint: value), pos, true}
      in .fixed64?
        value, pos, ok = read_fixed64(data, pos)
        return {nil, pos, false} unless ok
        {Field.new(number, wt, uint: value), pos, true}
      in .fixed32?
        value, pos, ok = read_fixed32(data, pos)
        return {nil, pos, false} unless ok
        {Field.new(number, wt, uint: value.to_u64), pos, true}
      in .length_delimited?
        payload, pos, ok = read_length_payload(data, pos)
        return {nil, pos, false} unless ok
        {length_field(number, payload, depth, max_depth, budget), pos, true}
      in .start_group?
        # Deprecated group: consume until the matching end-group tag, don't
        # surface the interior as a nested tree.
        pos, ok = skip_group(data, pos, number)
        return {nil, pos, false} unless ok
        {Field.new(number, WireType::StartGroup, skipped: true), pos, true}
      in .end_group?
        {nil, pos, false}
      end
    end

    # Length-delimited payload: varint length + that many bytes. Rejects a
    # length that would wrap or over-read the remaining buffer.
    private def read_length_payload(data : Bytes, pos : Int32) : {Bytes, Int32, Bool}
      len_u, pos, ok = read_varint(data, pos)
      return {Bytes.empty, pos, false} unless ok
      return {Bytes.empty, pos, false} if len_u > Int32::MAX.to_u64
      len = len_u.to_i32
      return {Bytes.empty, pos, false} if pos.to_i64 + len.to_i64 > data.size
      payload = data[pos, len]
      {payload, pos + len, true}
    end

    # Build a length-delimited field: always keep the raw bytes; add `string`
    # when valid UTF-8; add `message` when the payload parses cleanly as nested
    # protobuf. All three may coexist — that is the ambiguity report.
    private def length_field(number : UInt32, payload : Bytes, depth : Int32, max_depth : Int32, budget : Budget) : Field
      str = utf8_string?(payload)
      nested = nested_message?(payload, depth, max_depth, budget)
      Field.new(number, WireType::LengthDelimited, bytes: payload, string: str, message: nested)
    end

    # Nested-message probe. Empty payload is a clean empty message. Depth is
    # checked before recursing so a chain of empty length-delimited fields can't
    # recurse past the ceiling either.
    private def nested_message?(payload : Bytes, depth : Int32, max_depth : Int32, budget : Budget) : Message?
      return nil if depth + 1 > max_depth
      m = parse_message(payload, depth + 1, max_depth, budget)
      m.complete ? m : nil
    end

    # Valid UTF-8 only — no "printable" filter. Control bytes are legal UTF-8
    # and often meaningful (e.g. nested protobuf that also happens to be text).
    # Empty payload is a valid empty string.
    private def utf8_string?(payload : Bytes) : String?
      # Validated on the bytes, so an invalid payload — every level of a nested chain whose
      # length varints carry a high byte — costs no copy (`Utf8.text`'s reason).
      Unicode.valid?(payload) ? String.new(payload) : nil
    end

    # Skip a group opened by field `number` until its end-group tag. Nested
    # start-groups of any field number nest the skip depth; only the matching
    # end-group for `number` at depth 0 closes this group. Length/varint/fixed
    # fields inside are skipped without decoding. Never raises.
    private def skip_group(data : Bytes, pos : Int32, number : UInt32) : {Int32, Bool}
      depth = 1
      while depth > 0 && pos < data.size
        tag, pos, ok = read_varint(data, pos)
        return {pos, false} unless ok
        return {pos, false} if (tag >> 3) > MAX_FIELD_NUMBER # see `decode`: `to_u32` RAISES past 2^35
        field = (tag >> 3).to_u32
        wt = WireType.from_value?((tag & 0x7).to_u8) || return {pos, false}
        case wt
        in .start_group?
          depth += 1
        in .end_group?
          # End-group for a different field number mid-group is corrupt.
          return {pos, false} if depth == 1 && field != number
          depth -= 1
        in .varint?, .fixed64?, .fixed32?, .length_delimited?
          pos, ok = skip_value(data, pos, wt)
          return {pos, false} unless ok
        end
      end
      {pos, depth == 0}
    end

    # Advance past one scalar / length-delimited value (no field record).
    private def skip_value(data : Bytes, pos : Int32, wt : WireType) : {Int32, Bool}
      case wt
      in .varint?
        _, pos, ok = read_varint(data, pos)
        {pos, ok}
      in .fixed64?
        return {pos, false} if pos + 8 > data.size
        {pos + 8, true}
      in .fixed32?
        return {pos, false} if pos + 4 > data.size
        {pos + 4, true}
      in .length_delimited?
        _, pos, ok = read_length_payload(data, pos)
        {pos, ok}
      in .start_group?, .end_group?
        {pos, false}
      end
    end

    # Read a protobuf varint. Up to 10 bytes (64-bit value + overflow nibble).
    # Returns {value, new_pos, ok}. Public for `Lens`, which reads packed runs with it.
    def read_varint(data : Bytes, pos : Int32) : {UInt64, Int32, Bool}
      value = 0_u64
      shift = 0
      10.times do
        return {0_u64, pos, false} if pos >= data.size
        b = data[pos]
        pos += 1
        # The 10th byte holds bit 63 and nothing else: anything above 1 overflowed 64 bits,
        # and dropping those bits would read a malformed varint as a well-formed one.
        return {0_u64, pos, false} if shift == 63 && b > 1
        value |= (b.to_u64 & 0x7f_u64) << shift
        return {value, pos, true} if (b & 0x80) == 0
        shift += 7
      end
      # 10th byte still had continuation bit, or value overflowed 64 bits.
      {0_u64, pos, false}
    end

    private def read_fixed64(data : Bytes, pos : Int32) : {UInt64, Int32, Bool}
      return {0_u64, pos, false} if pos + 8 > data.size
      value = IO::ByteFormat::LittleEndian.decode(UInt64, data[pos, 8])
      {value, pos + 8, true}
    end

    private def read_fixed32(data : Bytes, pos : Int32) : {UInt32, Int32, Bool}
      return {0_u32, pos, false} if pos + 4 > data.size
      value = IO::ByteFormat::LittleEndian.decode(UInt32, data[pos, 4])
      {value, pos + 4, true}
    end
  end
end
