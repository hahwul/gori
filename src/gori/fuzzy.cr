require "./ascii_bytes"

module Gori
  # Fuzzy subsequence matcher (shared by command palette and project list picker).
  # A query matches text if every query character appears in-order (not necessarily
  # contiguous). Score rewards contiguous runs ("run" bonus) and earlier matches
  # (negative position penalty). Higher score = better match. Returns nil on failure.
  #
  # Used to deliver the "fzf feeling" for filtering without pulling in a heavy
  # dependency. See Verb::Registry#search and Tui::ProjectPicker#filtered_projects.
  module Fuzzy
    def self.score(query : String, text : String) : Int32?
      return 0 if query.empty?
      # Path completion scores every child against the same query. Keep the
      # reader local so each candidate needs no heap-allocated iterator.
      query_chars = Char::Reader.new(query)
      # On the first keystroke there is no run to track. String#index
      # gives a character offset, including after a multibyte prefix.
      if query.bytesize == 1
        first = query_chars.current_char
        return 14 if !text.empty? && text.byte_at(0) == first.ord
        return text.index(first).try { |index| 14 - index }
      end
      rank = Rank.new
      text.each_char_with_index(1) do |char, position|
        next unless char == query_chars.current_char
        rank.add(position)
        return rank.value unless query_chars.next_char?
      end
      nil
    end

    # The picker already lowercased the query. Fold an ASCII name
    # during the scan instead of allocating one string per candidate.
    # Count positions in the folded string, including expanded letters.
    def self.score_folded(query : String, text : String) : Int32?
      return 0 if query.empty?
      # One letter only needs the prefix through its first occurrence.
      # A multibyte suffix cannot affect the score of an ASCII prefix.
      if query.bytesize == 1 && 0x61 <= (letter = query.byte_at(0)) <= 0x7a
        return score_letter(query, letter, text)
      end
      if query.bytesize > 1 && AsciiBytes.missing_letter?(text.to_slice, query.byte_at(query.bytesize - 1))
        return nil
      end
      return score_unicode(query, text) unless AsciiBytes.ascii_only?(text.to_slice)
      return nil if query.bytesize > text.bytesize
      rank = Rank.new
      matched = 0
      text.to_slice.each_with_index do |byte, i|
        next unless AsciiBytes.downcase(byte) == query.byte_at(matched)
        rank.add(i + 1)
        matched += 1
        return rank.value if matched == query.bytesize
      end
      nil
    end

    # A non-ASCII letter can precede a literal match. Count characters
    # up to the earlier match, including any additional combining dots
    # from İ (the only default lowercase expansion).
    private def self.score_letter(query : String, letter : UInt8, text : String) : Int32?
      index = AsciiBytes.index_any(text.to_slice, 0, letter, letter - 0x20_u8)
      return nil if index == text.bytesize && !AsciiBytes.unicode_lowercase_source?(letter)
      if AsciiBytes.ascii_only?(text.to_slice[0, index])
        return index == text.bytesize ? nil : 14 - index
      end
      score_unicode_letter(query, letter, text, index)
    end

    private def self.score_unicode_letter(query : String, letter : UInt8, text : String, index : Int32) : Int32?
      if (source = AsciiBytes.unicode_lowercase_source(letter)) && (other = text.byte_index(source))
        index = Math.min(index, other)
      end
      return nil if index == text.bytesize
      return score(query, text.downcase) unless text.valid_encoding?
      position = text.byte_index_to_char_index(index) || return
      start = 0
      while (dot = text.byte_index("İ", start)) && dot < index
        position += 1
        start = dot + "İ".bytesize
      end
      14 - position
    end

    # Char#downcase yields the same sequence as String#downcase, so
    # a name like İpek can match both the i and the combining dot.
    private def self.score_unicode(query : String, text : String) : Int32?
      # Malformed legacy names must keep String#downcase's byte handling.
      return score(query, text.downcase) unless text.valid_encoding?
      chars = Char::Reader.new(query)
      rank = Rank.new
      position = 0
      text.each_char do |char|
        char.downcase do |folded|
          position += 1
          next unless folded == chars.current_char
          rank.add(position)
          return rank.value unless chars.next_char?
        end
      end
      nil
    end

    # Positions are one-based character offsets on both paths. Long
    # contiguous runs can overflow Int32 before the final clamp.
    private struct Rank
      @score = 0_i64
      @last = 0
      @run = 0

      def add(position : Int32) : Nil
        @run = position - @last == 1 ? @run + 1 : 1
        @last = position
        @score += 10_i64 + @run.to_i64 * 5 - position
      end

      def value : Int32
        @score.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
      end
    end
  end
end
