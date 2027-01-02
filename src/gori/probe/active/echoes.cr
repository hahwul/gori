require "html"
require "../../ascii_bytes"

module Gori
  module Probe
    module Active
      # Where a page shows a value it was asked with.
      module Echoes
        # One that is shorter stands in any page.
        MIN_VALUE = 3

        # The first `max` places of `value` in `page`: as it is, HTML-escaped, or with a `/` that was escaped
        # as well.
        def self.of(page : String, value : String, max : Int32) : Array(Int32)
          return [] of Int32 unless value.bytesize >= MIN_VALUE && value.valid_encoding? && !value[0].whitespace?
          bytes = page.to_slice
          spellings(value).flat_map { |text| offsets(bytes, text.to_slice, max) }.uniq!.sort!.first(max)
        end

        private def self.spellings(value : String) : Array(String)
          html = HTML.escape(value)
          return [value, html].uniq! unless value.includes?('/')
          slash = html.gsub("/", "&#x2F;")
          [value, html, value.gsub("/", "\\/"), value.gsub("/", "\\u002F"), html.gsub("/", "&#47;"), slash, slash.gsub("=", "&#x3D;")].uniq!
        end

        # The first `max` offsets of `needle` where it is no part of a longer word.
        private def self.offsets(bytes : Bytes, needle : Bytes, max : Int32) : Array(Int32)
          found = [] of Int32
          from = 0
          while found.size < max && (at = AsciiBytes.index(bytes, needle, from))
            from = at + needle.size
            next if (at > 0 && word?(bytes[at - 1]) && word?(needle[0])) || ((b = bytes[from]?) && word?(b) && word?(needle[-1]))
            found << at
          end
          found
        end

        private def self.word?(byte : UInt8) : Bool
          byte >= 0x80 || byte.unsafe_chr.ascii_alphanumeric? || byte == '_'.ord
        end
      end
    end
  end
end
