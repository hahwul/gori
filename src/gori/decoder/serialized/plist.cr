require "../serialized"
require "./plist_xml"

module Gori::Decoder::Serialized
  # Apple property lists, including the NSKeyedArchiver envelope. UID values name entries
  # in the archive's $objects array; they are never followed or instantiated. Binary plist
  # container back-references name the on-wire object-table index ($plist_ref), a separate
  # namespace from archive UIDs. $path is a JSON pointer to their first rendering. Shared
  # containers are emitted once to bound graph expansion.
  module Plist
    extend self

    MAGIC     = "bplist00".to_slice
    MAX_INPUT = 8 * 1024 * 1024

    def binary?(data : Bytes) : Bool
      data.size >= MAGIC.size && data[0, MAGIC.size] == MAGIC
    end

    def render(data : Bytes, *, indent : String? = nil) : BinaryDocument::Rendering
      return rejected("max_bytes") if data.size > MAX_INPUT
      return Xml.render(data, indent: indent) unless binary?(data)
      Serialized.build(data, indent) { |sink| Reader.new(data, sink) }
    end

    def rejected(reason : String) : BinaryDocument::Rendering
      BinaryDocument::Rendering.new(%({"$partial":"#{reason}"}), false, 0, reason, false)
    end

    def to_json(data : Bytes) : {String, Bool}
      r = render(data)
      {r.json, r.complete}
    end

    class Reader < Serialized::Reader
      @offsets = [] of Int32
      @paths = Hash(Int32, Array(String)).new
      @path = [] of String
      @ref_size = 0
      @table = 0

      def document(j : JSON::Builder) : Nil
        root = trailer || return bail(j, "malformed")
        value(j, root, 0)
        @pos = @data.size if ok?
      end

      # Validate every length in UInt64 before converting or allocating. The trailer is at
      # the END, so a capture cut cannot safely be recovered by guessing an offset table.
      private def trailer : Int32?
        return nil if @data.size < 41
        tail = @data[@data.size - 32, 32]
        width = tail[6].to_i
        @ref_size = tail[7].to_i
        return nil unless 1 <= width <= 8 && 1 <= @ref_size <= 8
        count = be(tail[8, 8])
        root = be(tail[16, 8])
        table = be(tail[24, 8])
        finish = (@data.size - 32).to_u64
        return nil unless count > 0 && count <= MAX_ITEMS && root < count
        return nil unless table >= 9 && table <= finish && count <= (finish - table) // width
        return nil unless table + count * width == finish
        @table = table.to_i
        return nil unless offsets(count.to_i, width)
        root.to_i
      end

      private def offsets(count : Int32, width : Int32) : Bool
        count.times do |i|
          offset = be(@data[@table + i * width, width])
          return false unless offset >= 8 && offset < @table
          @offsets << offset.to_i
        end
        true
      end

      private def value(j : JSON::Builder, index : Int32, depth : Int32) : Nil
        return unless step?(j, depth)
        return bail(j, "invalid_reference") unless 0 <= index < @offsets.size
        @pos = @offsets[index]
        marker = byte || return bail(j, "malformed")
        kind, info = marker >> 4, marker & 15
        return unless first?(j, kind, index)
        case kind
        when 0              then simple(j, info)
        when 1              then integer(j, info)
        when 2              then real(j, info)
        when 3              then date(j, info)
        when 4, 5, 6, 7     then string(j, kind, info)
        when 8              then uid(j, info)
        when 10, 11, 12, 13 then container(j, kind, info, depth)
        else                     bail(j, "unsupported")
        end
      end

      private def first?(j : JSON::Builder, kind : UInt8, index : Int32) : Bool
        return true if kind < 10
        if path = @paths[index]?
          # Charge before escaping or joining a potentially long dictionary-key path.
          return false unless room?(j, path.sum(0_i64) { |part| part.bytesize.to_i64 + 1 } * 12)
          pointer = path.map(&.gsub("~", "~0").gsub("/", "~1")).join("/")
          j.object do
            j.field "$plist_ref", index
            j.field "$path", path.empty? ? "" : "/#{pointer}"
          end
          return false
        end
        @paths[index] = @path.dup
        true
      end

      # All object reads stop BEFORE the offset table, even if the physical body has bytes.
      private def raw(n : Int32) : Bytes?
        return nil if n < 0 || @pos > @table || n > @table - @pos
        take(n)
      end

      private def length(info : UInt8) : Int32?
        return info.to_i if info < 15
        head = raw(1).try(&.[0]) || return nil
        return nil unless head >> 4 == 1 && (head & 15) <= 3
        bytes = raw(1 << (head & 15)) || return nil
        count = be(bytes)
        count <= @table.to_u64 ? count.to_i : nil
      end

      private def simple(j : JSON::Builder, info : UInt8) : Nil
        case info
        when 0 then j.null
        when 8 then j.bool(false)
        when 9 then j.bool(true)
        else        return bail(j, "unsupported")
        end
        got!
      end

      private def integer(j : JSON::Builder, info : UInt8) : Nil
        return bail(j, "unsupported") if info > 4
        bytes = raw(1 << info) || return bail(j, "malformed")
        got!
        if bytes.size == 16
          j.object { j.field "$integer128", bytes.hexstring }
        elsif bytes.size == 8
          j.number(be(bytes).to_i64!)
        else
          j.number(be(bytes))
        end
      end

      private def real(j : JSON::Builder, info : UInt8) : Nil
        return bail(j, "unsupported") unless info.in?(2, 3)
        bytes = raw(1 << info) || return bail(j, "malformed")
        got!
        number(j, info == 2 ? be(bytes).to_u32.unsafe_as(Float32).to_f64 : be(bytes).unsafe_as(Float64))
      end

      private def date(j : JSON::Builder, info : UInt8) : Nil
        return bail(j, "unsupported") unless info == 3
        bytes = raw(8) || return bail(j, "malformed")
        got!
        # Seconds since 2001-01-01T00:00:00Z. Keep the original IEEE value, including NaN,
        # rather than round/truncate it through a platform date/time implementation.
        j.object { j.field("$apple_date") { number(j, be(bytes).unsafe_as(Float64)) } }
      end

      private def room?(j : JSON::Builder, worst : Int64) : Bool
        return true if worst < MAX_JSON_BYTES - produced - 1024
        bail(j, "max_bytes")
        false
      end

      private def string(j : JSON::Builder, kind : UInt8, info : UInt8) : Nil
        count = length(info) || return bail(j, "malformed")
        width = kind == 6 ? 2 : 1
        return bail(j, "malformed") if count > (@table - @pos) // width
        bytes = raw(count * width) || return bail(j, "malformed")
        return unless room?(j, bytes.size.to_i64 * 6)
        got!
        case kind
        when 4 then blob(j, bytes)
        when 5 then ascii(j, bytes)
        when 6 then utf16(j, bytes)
        else        text(j, bytes)
        end
      end

      private def ascii(j : JSON::Builder, bytes : Bytes) : Nil
        if bytes.any? { |b| b >= 0x80 }
          j.object { j.field "$str_invalid_ascii", Base64.strict_encode(bytes) }
        else
          text(j, bytes)
        end
      end

      private def utf16(j : JSON::Builder, bytes : Bytes) : Nil
        if text = utf16_text(bytes)
          j.string(text)
        else
          j.object { j.field "$str_invalid_utf16be", Base64.strict_encode(bytes) }
        end
      end

      # A byte reader rather than String's encoding converter: the latter introduces an
      # iconv dependency on Windows, where the static distribution does not link it.
      private def utf16_text(bytes : Bytes) : String?
        String.build do |io|
          i = 0
          while i < bytes.size
            high = be(bytes[i, 2]).to_i
            i += 2
            if 0xd800 <= high <= 0xdbff
              return nil if i >= bytes.size
              low = be(bytes[i, 2]).to_i
              return nil unless 0xdc00 <= low <= 0xdfff
              i += 2
              io << (0x10000 + ((high - 0xd800) << 10) + low - 0xdc00).chr
            elsif 0xdc00 <= high <= 0xdfff
              return nil
            else
              io << high.chr
            end
          end
        end
      end

      private def uid(j : JSON::Builder, info : UInt8) : Nil
        bytes = raw(info.to_i + 1) || return bail(j, "malformed")
        got!
        j.object do
          bytes.size <= 8 ? j.field("$uid", be(bytes)) : j.field("$uid_hex", bytes.hexstring)
        end
      end

      private def container(j : JSON::Builder, kind : UInt8, info : UInt8, depth : Int32) : Nil
        count = length(info) || return bail(j, "malformed")
        width = @ref_size * (kind == 13 ? 2 : 1)
        return bail(j, "malformed") if count > (@table - @pos) // width
        start = @pos
        got!
        case kind
        when 13 then dictionary(j, start, count, depth)
        when 10 then array(j, start, count, depth)
        else
          j.object do
            name = kind == 11 ? "$ordered_set" : "$set"
            j.field(name) do
              @path << name
              array(j, start, count, depth)
              @path.pop
            end
          end
        end
      end

      private def reference(at : Int32) : Int32
        ref = be(@data[at, @ref_size])
        ref < @offsets.size ? ref.to_i : -1
      end

      private def array(j : JSON::Builder, start : Int32, count : Int32, depth : Int32) : Nil
        j.array do
          count.times do |i|
            @path << i.to_s
            value(j, reference(start + i * @ref_size), depth + 1)
            @path.pop
            break unless ok?
          end
        end
      end

      private def dictionary(j : JSON::Builder, start : Int32, count : Int32, depth : Int32) : Nil
        j.object do
          count.times do |i|
            key = scratch { |kj| value(kj, reference(start + i * @ref_size), depth + 1) }
            unless ok?
              j.field "$partial", stop
              break
            end
            # A plist dict key must be a string. Do not coerce a malformed key into one.
            unless key.starts_with?('"')
              j.field("$partial") { bail(j, "non_string_key") }
              break
            end
            name = JSON.parse(key).as_s
            j.field(name) do
              @path << name
              value(j, reference(start + (count + i) * @ref_size), depth + 1)
              @path.pop
            end
            break unless ok?
          end
        end
      end
    end
  end
end
