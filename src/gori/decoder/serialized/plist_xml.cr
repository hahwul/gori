require "../../import/xml_mini"

module Gori::Decoder::Serialized::Plist
  # Reuse the bounded XML reader without adding a native XML dependency. Only Apple's
  # conventional plist declaration is stripped, anchored in the prolog; every other DTD is
  # refused by XmlMini. No declaration is fetched, and no runtime classes are instantiated.
  module Xml
    extend self

    PROLOG = /\A(\x{feff}?\s*(?:<\?xml\s[^?]*\?>\s*)?)<!DOCTYPE\s+plist\s+PUBLIC\s+(["'])-\/\/Apple\/\/DTD PLIST 1\.0\/\/EN\2\s+(["'])http:\/\/www\.apple\.com\/DTDs\/PropertyList-1\.0\.dtd\3\s*>/
    HEAD   = /\A\x{feff}?\s*(?:<\?xml\s[^?]*\?>\s*)?<plist(?:\s|>)/

    def claims?(data : Bytes) : Bool
      return false if data.empty?
      return false unless data[0].in?(9, 10, 13, 32, 60, 239)
      prefix = String.new(data[0, Math.min(data.size, 4096)])
      # A UTF-8 codepoint may straddle the sniff window. Only the ASCII prolog is
      # matched here; the renderer checks the complete document without scrubbing.
      prefix = prefix.scrub unless prefix.valid_encoding?
      !!HEAD.match(prefix.sub(PROLOG, "\\1"))
    end

    DECLARATION = /\A\x{feff}?\s*<\?xml\s([^?]*)\?>/
    ENCODING    = /(?:^|\s)encoding\s*=\s*(["'])([^"']+)\1/

    private def utf8_declaration?(text : String) : Bool
      declaration = DECLARATION.match(text)
      return true unless declaration
      encoding = ENCODING.match(declaration[1])
      !encoding || encoding[2].downcase.in?("utf-8", "utf8")
    end

    def render(data : Bytes, *, indent : String? = nil) : BinaryDocument::Rendering
      text = String.new(data)
      return Plist.rejected("malformed") unless text.valid_encoding?
      return Plist.rejected("unsupported_encoding") unless utf8_declaration?(text)
      root = Import::XmlMini.parse(text.sub(PROLOG, "\\1"),
        Import::XmlMini::Limits.new(max_bytes: MAX_INPUT, max_nodes: MAX_ITEMS,
          max_depth: MAX_DEPTH, preserve_whitespace: true))
      return Plist.rejected("malformed") unless root.local == "plist" && root.uri.empty? &&
                                                root.children.size == 1 && root.text.blank?
      Serialized.build(data, indent) { |sink| Reader.new(data, sink, root.children[0]) }
    rescue
      Plist.rejected("malformed")
    end

    class Reader < Serialized::Reader
      def initialize(data : Bytes, sink : IO::Memory, @root : Import::XmlMini::Node)
        super(data, sink)
      end

      def document(j : JSON::Builder) : Nil
        value(j, @root, 0)
        @pos = @data.size if ok?
      end

      private def value(j : JSON::Builder, node : Import::XmlMini::Node, depth : Int32) : Nil
        return unless step?(j, depth)
        return bail(j, "malformed") unless node.uri.empty? && node.attrs.empty?
        if node.local.in?("dict", "array")
          return bail(j, "malformed") unless node.text.blank?
          got!
          node.local == "dict" ? dictionary(j, node, depth) : array(j, node, depth)
        else
          return bail(j, "malformed") unless node.children.empty?
          scalar(j, node)
        end
      end

      private def scalar(j : JSON::Builder, node : Import::XmlMini::Node) : Nil
        text = node.text
        # JSON escaping can multiply a string sixfold. Bound before writing a scalar, not
        # only between nodes; a single data/string node can otherwise exceed the budget.
        return bail(j, "max_bytes") if text.bytesize.to_i64 * 6 >= MAX_JSON_BYTES - produced - 1024
        case node.local
        when "string" then j.string(text)
        when "integer"
          value = text.strip.to_i128? || return bail(j, "malformed")
          j.number(value)
        when "real"
          value = text.strip.to_f64? || return bail(j, "malformed")
          number(j, value)
        when "true", "false"
          return bail(j, "malformed") unless text.blank?
          j.bool(node.local == "true")
        when "data" then return data(j, text)
        when "date"
          j.object { j.field "$date", text }
        else return bail(j, "unsupported")
        end
        got!
      rescue
        bail(j, "malformed")
      end

      private def data(j : JSON::Builder, text : String) : Nil
        encoded = text.gsub(/\s+/, "")
        return bail(j, "malformed") unless /\A[A-Za-z0-9+\/]*={0,2}\z/.matches?(encoded)
        bytes = Base64.decode(encoded)
        got!
        blob(j, bytes)
      rescue
        bail(j, "malformed")
      end

      private def array(j : JSON::Builder, node : Import::XmlMini::Node, depth : Int32) : Nil
        j.array do
          node.children.each do |child|
            value(j, child, depth + 1)
            break unless ok?
          end
        end
      end

      private def dictionary(j : JSON::Builder, node : Import::XmlMini::Node, depth : Int32) : Nil
        j.object do
          if node.children.size.odd?
            j.field("$partial") { bail(j, "malformed") }
            next
          end
          node.children.each_slice(2) do |pair|
            key, val = pair
            unless key.local == "key" && key.uri.empty? && key.children.empty? && key.attrs.empty?
              j.field("$partial") { bail(j, "non_string_key") }
              break
            end
            unless afford? && key.text.bytesize.to_i64 * 6 < MAX_JSON_BYTES - produced - 1024
              halt("max_bytes")
              j.field "$partial", stop
              break
            end
            j.field(key.text) { value(j, val, depth + 1) }
            break unless ok?
          end
        end
      end
    end
  end
end
