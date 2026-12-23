module Gori
  # Characters a capture spells with an escape. Converting a body (`Repeater::Transform`) writes
  # the decoded text into the tab, where it is still the page's: a form's `%C2%A7` becomes a `§`
  # that the captured bytes do not hold, and reads as one the operator typed.
  #
  # Only the character is looked for, never the text around it: a conversion also joins, flattens
  # and re-escapes that text, so a page could shape a chain no comparison would recognize.
  module CapturedText
    # Whether `text` holds `char` as itself or behind a percent, JSON or XML escape.
    def self.spells?(text : String, char : Char) : Bool
      text.includes?(char) || escapes(text, char) > 0
    end

    # Whether a `char` of `text` may be one that `captured` spelled with an escape: a conversion
    # leaves fewer of the escapes than the capture has.
    def self.decoded?(text : String, captured : String, char : Char) : Bool
      count = escapes(captured, char)
      count > 0 && escapes(text, char) < count
    end

    # How often `text` spells `char` with an escape: `%C2%A7` (either byte may stand raw),
    # `\u00a7`, `&#167;`, `&#xa7;`.
    def self.escapes(text : String, char : Char) : Int32
      bytes = text.to_slice
      utf8 = char.to_s.to_slice
      count = 0
      i = 0
      while i < bytes.size
        width = case bytes.unsafe_fetch(i)
                when '%'.ord, utf8[0] then percent_width(bytes, i, utf8)
                when '\\'.ord         then json_width(bytes, i, char.ord)
                when '&'.ord          then xml_width(bytes, i, char.ord)
                else                       0
                end
        count += 1 if width > 0
        i += Math.max(width, 1)
      end
      count
    end

    # 0 when it is not `utf8` here, or is but with no byte escaped.
    private def self.percent_width(bytes : Bytes, at : Int32, utf8 : Bytes) : Int32
      i = at
      utf8.each do |byte|
        if bytes[i]? == byte
          i += 1
        elsif bytes[i]? == '%'.ord && number(bytes, i + 1, 2, 16) == byte
          i += 3
        else
          return 0
        end
      end
      i - at > utf8.size ? i - at : 0
    end

    private def self.json_width(bytes : Bytes, at : Int32, codepoint : Int32) : Int32
      bytes[at + 1]? == 'u'.ord && number(bytes, at + 2, 4, 16) == codepoint ? 6 : 0
    end

    private def self.xml_width(bytes : Bytes, at : Int32, codepoint : Int32) : Int32
      return 0 unless bytes[at + 1]? == '#'.ord
      i = at + 2
      base = 10
      if bytes[i]?.in?('x'.ord, 'X'.ord)
        base = 16
        i += 1
      end
      value = 0
      while value <= codepoint && (digit = bytes[i]?.try(&.unsafe_chr.to_i?(base)))
        value = value * base + digit
        i += 1
      end
      value == codepoint ? i - at : 0
    end

    private def self.number(bytes : Bytes, at : Int32, digits : Int32, base : Int32) : Int32?
      value = 0
      digits.times do |n|
        digit = bytes[at + n]?.try(&.unsafe_chr.to_i?(base)) || return nil
        value = value * base + digit
      end
      value
    end
  end
end
