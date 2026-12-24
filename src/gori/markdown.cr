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
      # scrub: captured values (target/host/method/title, e.g. an h2 :path with a raw byte) can
      # be invalid UTF-8, which would make the PCRE gsub raise and crash the markdown/text export.
      s.scrub.gsub(/[[:cntrl:]]+/, " ").strip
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
      s = s.scrub.delete { |c| c.control? && c != '\n' && c != '\t' }
      mark = fence(s)
      "#{mark}\n#{s}#{"\n" unless s.ends_with?('\n')}#{mark}\n"
    end

    # Backticks that open a block (or a span, with `min` 1) nothing in `content` can close: only a
    # run at least as long does.
    def self.fence(content : String, min : Int32 = 3) : String
      longest = run = 0
      content.each_byte do |b|
        run = b == 0x60_u8 ? run + 1 : 0
        longest = run if run > longest
      end
      "`" * {min, longest + 1}.max
    end

    private LINK   = "]("
    private HTML   = /<[A-Za-z\/!?]/
    private ENTITY = /&(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9A-Fa-f]+);/
    private ESCAPE = /\\[!-\/:-@\[-`{-~]/
    # What opens and what closes `*…*`, `~…~` and `_…_`.
    private EMPHASIS = [
      {/\*[^\s*]/, /[^\s*]\*/},
      {/~[^\s~]/, /[^\s~]~/},
      {/(?<![\p{L}\p{N}_])_+[^\s_]/, /[^\s_]_+(?![\p{L}\p{N}_])/},
    ]

    # Would a renderer read any of `s` as markup? Errs towards yes, and each test is one pass: `s`
    # can be as long as a target makes it. An `_` inside a word is text, so `/_next/a_b` is not
    # markup and `/__x__/` is.
    private def self.active?(s : String) : Bool
      s.includes?('`') || s.includes?(LINK) || s.matches?(HTML) || s.matches?(ENTITY) || s.matches?(ESCAPE) ||
        EMPHASIS.any? { |(open, shut)| s.matches?(open) && s.matches?(shut) }
    end

    # Pairs of single backticks only. A longer run or an escaped one pairs by other rules, so `s`
    # comes back whole and counts as markup.
    private def self.without_code_spans(s : String) : String
      return s if s.includes?("``") || s.includes?("\\`")
      s.gsub(/`[^`]+`/, ".")
    end
  end
end
