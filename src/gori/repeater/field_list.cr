require "base64"
require "json"

module Gori::Repeater
  # A FIELD-NATIVE HTTP/2 / HTTP/3 request as a document: the exact HPACK/QPACK field list and
  # the body, in the JSON `gori run repeater h2 --fields FILE` reads and the Repeater tab's
  # field-list editor holds. One reader and one writer, so a list written by one surface is the
  # list another sends.
  #
  #   {"fields": [[":method", "GET"], [":path", "/"], …], "body": "…" | "body_base64": "…"}
  #
  # or the bare `[[name, value], …]` array. NOTHING in a pair is normalized (P7): a duplicate or
  # late pseudo-header, an uppercase name, a leading space, and a CR, LF or NUL written as a
  # JSON escape are the payload. What is refused is a DOCUMENT that does not say which request
  # it is: a misspelled key would otherwise drop the body and send a different one.
  #
  # A JSON string is Unicode, so a name or value that is not valid UTF-8 has no spelling here
  # and `to_document` refuses it. A body has `body_base64`.
  struct FieldList
    class Error < Gori::Error
    end

    getter fields : Array({String, String})
    getter body : Bytes?

    def initialize(@fields, @body = nil)
    end

    KEYS = {"fields", "body", "body_base64"}

    def self.parse(text : String) : FieldList
      doc = begin
        JSON.parse(text.lchop('\uFEFF'))
      rescue ex : JSON::ParseException
        raise Error.new("not valid JSON: #{ex.message}")
      end
      if arr = doc.as_a?
        return new(pairs(arr))
      end
      obj = doc.as_h?
      arr = obj.try(&.["fields"]?).try(&.as_a?)
      raise Error.new("expected a [[name,value],…] array or {\"fields\":[…]}") unless obj && arr
      refuse_repeated_key(text)
      if unknown = obj.keys.find { |k| !KEYS.includes?(k) }
        raise Error.new("unknown key #{unknown.inspect} — use \"fields\" with \"body\" or \"body_base64\"")
      end
      new(pairs(arr), body_in(obj))
    end

    # The pair rule itself, for a caller that already holds the array (MCP's `h2_fields`).
    def self.pairs(arr : Array(JSON::Any)) : Array({String, String})
      raise Error.new("the field list is empty") if arr.empty?
      arr.map_with_index(1) do |item, i|
        pair = item.as_a?
        raise Error.new("field #{i} must be a [name, value] pair") unless pair && pair.size == 2
        name = pair[0].as_s?
        value = pair[1].as_s?
        raise Error.new("field #{i}: the name and the value must both be strings") if name.nil? || value.nil?
        {name, value}
      end
    end

    private def self.body_in(obj : Hash(String, JSON::Any)) : Bytes?
      text = present(obj["body"]?)
      encoded = present(obj["body_base64"]?)
      raise Error.new("give \"body\" or \"body_base64\", not both") if text && encoded
      if encoded
        b64 = encoded.as_s? || raise Error.new("\"body_base64\" must be a string")
        return Base64.decode(b64) rescue raise Error.new("\"body_base64\" is not valid base64")
      end
      return nil unless text
      (text.as_s? || raise Error.new("\"body\" must be a string; use \"body_base64\" for exact octets")).to_slice
    end

    # `JSON.parse` keeps the last of a repeated key, so the other `body` on screen would be
    # dropped with no notice.
    private def self.refuse_repeated_key(text : String) : Nil
      seen = Set(String).new
      pull = JSON::PullParser.new(text.lchop('\uFEFF'))
      pull.read_object do |key|
        raise Error.new("the key #{key.inspect} appears twice") unless seen.add?(key)
        pull.skip
      end
    end

    # A `null` is an absent key, which is how a generator writes "no body".
    private def self.present(value : JSON::Any?) : JSON::Any?
      value unless value.try(&.raw).nil?
    end

    # The document `parse` reads back to this same list, one field per line.
    def to_document : String
      fields.each do |(name, value)|
        next if name.valid_encoding? && value.valid_encoding?
        raise Error.new("the field #{name.scrub.inspect} holds bytes that are not UTF-8, which a JSON field list cannot spell")
      end
      String.build do |io|
        io << "{\n  \"fields\": [\n"
        fields.each_with_index do |(name, value), i|
          io << "    ["
          name.to_json(io)
          io << ", "
          value.to_json(io)
          io << (i == fields.size - 1 ? "]\n" : "],\n")
        end
        io << "  ]"
        if (b = body) && !b.empty?
          text = String.new(b)
          if text.valid_encoding?
            io << ",\n  \"body\": "
            text.to_json(io)
          else
            io << ",\n  \"body_base64\": \"" << Base64.strict_encode(b) << '"'
          end
        end
        io << "\n}\n"
      end
    end

    # The first `:method` / `:path`, the ones a conformant receiver routes on, as they stand.
    # nil where the list names none.
    def method : String?
      first(":method")
    end

    def path : String?
      first(":path")
    end

    private def first(name : String) : String?
      fields.find { |(n, _)| n == name }.try(&.[1])
    end
  end
end
