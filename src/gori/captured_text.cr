module Gori
  # A character a capture spells, as itself or behind an escape. Converting a body
  # (`Repeater::Transform`) writes the decoded text into the tab, where it is still the page's.
  #
  # Only the character is looked for, never the text around it: a conversion also joins, flattens
  # and re-escapes that text, so a page could shape a chain no comparison would recognize.
  module CapturedText
    # Whether `bytes` holds `char` as it is or behind a percent, JSON or XML escape: `%C2%A6`
    # (either byte may stand raw), `\u00a6`, `&#166;`, `&#xa6;`.
    def self.spells?(bytes : Bytes, char : Char) : Bool
      utf8 = char.to_s.to_slice
      i = 0
      while i < bytes.size
        case bytes.unsafe_fetch(i)
        when '%'.ord, utf8[0] then return true if percent?(bytes, i, utf8)
        when '\\'.ord         then return true if json?(bytes, i, char.ord)
        when '&'.ord          then return true if xml?(bytes, i, char.ord)
        end
        i += 1
      end
      false
    end

    private def self.percent?(bytes : Bytes, at : Int32, utf8 : Bytes) : Bool
      i = at
      utf8.all? do |byte|
        if bytes[i]? == byte
          i += 1
        elsif bytes[i]? == '%'.ord && number(bytes, i + 1, 2, 16) == byte
          i += 3
        end
      end
    end

    private def self.json?(bytes : Bytes, at : Int32, codepoint : Int32) : Bool
      bytes[at + 1]? == 'u'.ord && number(bytes, at + 2, 4, 16) == codepoint
    end

    private def self.xml?(bytes : Bytes, at : Int32, codepoint : Int32) : Bool
      return false unless bytes[at + 1]? == '#'.ord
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
      value == codepoint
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
