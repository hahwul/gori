require "./ascii_bytes"
require "./utf8"

module Gori
  # Captured text inside Markdown gori writes (an issue report, an LLM transcript). A target picks
  # its own header values and paths, and `![x](http://evil.test/i.png)` in a report is a request to
  # evil.test from whoever opens it.
  #
  # Only text that would render as something else is changed, so an ordinary title or URL reads and
  # copies as captured. Never for what the operator wrote as Markdown (an issue's notes).
  module Markdown
    # Collapse control characters (CR/LF/tab/…) to a single space so a value with embedded
    # newlines can't break the single-line structure it sits in.
    def self.one_line(s : String) : String
      # Repair malformed input before looking at C1 pairs. Only copy
      # runs between controls, emitting a single space for each gap.
      return s.strip if AsciiBytes.printable?(s.to_slice)
      text = Utf8.subject(s)
      bytes = text.to_slice
      first = next_control(bytes, 0) || return text.strip
      start = 0
      String.build(bytes.size) do |io|
        pos = first
        loop do
          if pos > start
            io.write bytes[start, pos - start]
            io << ' '
          end
          start = pos + (bytes[pos] == 0xc2 ? 2 : 1)
          pos = next_control(bytes, start) || break
        end
        io.write bytes[start..]
      end.strip
    end

    # On valid UTF-8, [[:cntrl:]] is C0, DEL or C1 (C2 80..9F).
    # Format characters and private-use scalars still belong in titles.
    private def self.next_control(bytes : Bytes, start : Int32) : Int32?
      i = start
      while i < bytes.size
        b = bytes[i]
        return i if b < 0x20 || b == 0x7f || (b == 0xc2 && bytes[i + 1] <= 0x9f)
        i += 1
      end
      nil
    end

    # Prose: a title, a detail. One line that renders as the characters of `s`. Code spans are the
    # exception and stay code, because operators write them in titles and nothing inside one is live.
    def self.escape(s : String) : String
      s = one_line(s)
      return s unless active?(without_code_spans(s))
      s.gsub(/[\\`*_\[\]<&~]/) { |c| "\\#{c}" } # `]` too: a `![x` beside it on the line is another value's
    end

    # A value to copy: a URL, a host, a method. One line, as it is or in a code span, never with a
    # backslash added. A lone `*` counts too: the same path in the label beside a URL holds the
    # other one of the pair.
    def self.exact(s : String) : String
      s = one_line(s)
      s.includes?('*') || active?(s) ? code(s) : s
    end

    # `s` as a code span, whatever backticks it holds. Padded when it starts or ends with one, which
    # would otherwise lengthen the fence.
    def self.code(s : String) : String
      mark = fence(s, 1)
      pad = s.starts_with?('`') || s.ends_with?('`') ? " " : ""
      "#{mark}#{pad}#{s}#{pad}#{mark}"
    end

    # `s` as a code block of its own, ending in a newline. Without its control characters, which a
    # report drops from notes (`Issues::Export.scrub_controls`): one of them between two runs of
    # backticks would leave a run longer than the fence.
    def self.block(s : String) : String
      s = scrub_controls(s)
      mark = fence(s)
      "#{mark}\n#{s}#{"\n" unless s.ends_with?('\n')}#{mark}\n"
    end

    # Preserve line breaks and tabs in both fenced blocks and issue notes.
    def self.scrub_controls(s : String) : String
      bytes = s.to_slice
      start = special_byte(bytes) || return s
      reader = Char::Reader.new(s, start)
      result = nil
      from = 0
      while reader.has_next?
        ch = reader.current_char
        if reader.error || drop_control?(ch)
          # Adjacent deletions have no text to copy between them.
          if reader.pos > from || reader.error
            io = result ||= String::Builder.new(s.bytesize - from)
            io.write bytes[from, reader.pos - from] if reader.pos > from
            io << Char::REPLACEMENT if reader.error
          end
          from = reader.pos + reader.current_char_width
        end
        # Resume byte scanning after Unicode or a deleted character.
        reader.next_char
        if ' ' <= reader.current_char <= '~'
          pos = reader.pos + 1
          distance = special_byte(bytes[pos..]) || break
          reader.pos = pos + distance
        end
      end
      return s.byte_slice(from) unless result
      result.write bytes[from..]
      result.to_s
    end

    # The allowed ASCII bytes stay unchanged, including tabs and LF.
    private def self.special_byte(bytes : Bytes) : Int32?
      bytes.index { |b| b >= 0x7f || (b < 0x20 && b != 9 && b != 10) }
    end

    # Assigned Hangul syllables and unified Han ideographs are letters.
    # Keep Crystal's control? decision for format, private-use and
    # unassigned characters, including gaps outside these two blocks.
    private def self.drop_control?(ch : Char) : Bool
      return false if '가' <= ch <= '힣' || '一' <= ch <= '\u9fa5'
      ch.control? && ch != '\n' && ch != '\t'
    end

    # Backticks that open a block (or a span, with `min` 1) nothing in `content` can close: only a
    # run at least as long does.
    def self.fence(content : String, min : Int32 = 3) : String
      longest = run = 0
      offset = 0
      # Skip long gaps. Scan nearby ticks together so dense markup does
      # not pay a separate search per tick. A run can span two chunks.
      while start = content.byte_index(0x60_u8, offset)
        run = 0 if start > offset
        size = Math.min(128, content.bytesize - start)
        content.to_slice[start, size].each do |b|
          run = b == 0x60_u8 ? run &+ 1 : 0
          longest = Math.max(longest, run)
        end
        offset = start + size
      end
      "`" * {min, longest + 1}.max
    end

    private LINK   = "]("
    private HTML   = /<[A-Za-z\/!?]/
    private ENTITY = /&(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9A-Fa-f]+);/
    private ESCAPE = /\\[!-\/:-@\[-`{-~]/
    # What opens and what closes `*…*`, `~…~` and `_…_`.
    private EMPHASIS = [
      {'*', /\*[^\s*]/, /[^\s*]\*/},
      {'~', /~[^\s~]/, /[^\s~]~/},
      {'_', /(?<![\p{L}\p{N}_])_+[^\s_]/, /[^\s_]_+(?![\p{L}\p{N}_])/},
    ]

    # Would a renderer read any of `s` as markup? Errs towards yes, and each test is one pass: `s`
    # can be as long as a target makes it. An `_` inside a word is text, so `/_next/a_b` is not
    # markup and `/__x__/` is.
    private def self.active?(s : String) : Bool
      return true if s.includes?('`') || s.includes?(LINK)
      return true if s.includes?('<') && s.matches?(HTML)
      return true if s.includes?('&') && s.matches?(ENTITY)
      return true if s.includes?('\\') && s.matches?(ESCAPE)
      EMPHASIS.any? { |(marker, open, shut)| s.includes?(marker) && s.matches?(open) && s.matches?(shut) }
    end

    # Pairs of single backticks only. A longer run or an escaped one pairs by other rules, so `s`
    # comes back whole and counts as markup.
    private def self.without_code_spans(s : String) : String
      return s unless s.includes?('`')
      return s if s.includes?("``") || s.includes?("\\`")
      s.gsub(/`[^`]+`/, ".")
    end
  end
end
