module Gori
  module Probe
    module Passive
      # A cookie's `Expires` as a browser reads it (RFC 6265 §5.1.1): an hour, a day, a month and a
      # year in whatever order and between whatever separators, so `Thu Jan 01 1970 00:00:00
      # GMT+0000 (Coordinated Universal Time)`, which a script's `Date` prints, is a date too.
      #
      # It raises for nothing. The HTTP format's parser does, once for each `expires=x` of a head.
      module CookieDate
        MONTHS     = {"jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"}
        MAX_TOKENS = 16

        def self.parse(value : String) : Time?
          clock = nil.as({Int32, Int32, Int32}?)
          day = month = year = nil.as(Int32?)
          each_token(value.to_slice) do |token|
            if clock.nil? && (clock = clock(token))
            elsif day.nil? && (day = number(token, 1, 2))
            elsif month.nil? && (month = month(token))
            elsif year.nil?
              year = number(token, 2, 4)
            end
          end
          time(year, month, day, clock) if year && month && day && clock
        end

        private def self.time(year : Int32, month : Int32, day : Int32, clock : {Int32, Int32, Int32}) : Time?
          year += year < 70 ? 2000 : 1900 if year < 100
          hour, minute, second = clock
          # The RFC reads no date before 1601 either. Chrome does, as one long past.
          return if hour > 23 || minute > 59 || second > 59
          Time.utc(year, month, day, hour, minute, second) if 1 <= day <= Time.days_in_month(year, month)
        end

        private def self.each_token(value : Bytes, & : Bytes ->) : Nil
          rest = value
          MAX_TOKENS.times do
            from = rest.index { |b| !separator?(b) } || return
            rest = rest[from..]
            size = rest.index { |b| separator?(b) } || rest.size
            yield rest[0, size]
            rest = rest[size..]
          end
        end

        private def self.separator?(b : UInt8) : Bool
          b == 0x09 || 0x20 <= b <= 0x2f || 0x3b <= b <= 0x40 || 0x5b <= b <= 0x60 || 0x7b <= b <= 0x7e
        end

        private def self.month(token : Bytes) : Int32?
          MONTHS.index { |name| AsciiBytes.starts_with_ci?(token, name.to_slice) }.try(&.+(1))
        end

        # The digits a token opens with, when they are `least` to `most`.
        private def self.number(token : Bytes, least : Int32, most : Int32) : Int32?
          n = value = 0
          while n < token.size && 0x30 <= (b = token[n]) <= 0x39
            return if (n += 1) > most
            value = value * 10 + (b - 0x30)
          end
          value if n >= least
        end

        # `hh:mm:ss`, whatever follows the seconds.
        private def self.clock(token : Bytes) : {Int32, Int32, Int32}?
          return unless one = token.index(0x3a_u8)
          return unless two = token.index(0x3a_u8, one + 1)
          return if one > 2 || two - one > 3
          hour, minute, second = number(token[0, one], 1, 2), number(token[one + 1, two - one - 1], 1, 2), number(token[two + 1..], 1, 2)
          {hour, minute, second} if hour && minute && second
        end
      end
    end
  end
end
