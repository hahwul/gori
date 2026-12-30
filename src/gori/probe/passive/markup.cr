require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      COMMENT_OPEN  = "<!--".to_slice
      COMMENT_CLOSE = "-->".to_slice
      SCRIPT_OPEN   = "<script".to_slice
      SCRIPT_CLOSE  = "</script".to_slice

      # An HTML page without its comments, one that never closes running to the end as in a browser.
      # A `"<!--"` inside a script is a string, so scripts are stepped over whole. One pass, because
      # the page chooses how many comments there are.
      def self.without_comments(text : String) : String
        bytes = text.to_slice
        comment = AsciiBytes.index_ci(bytes, COMMENT_OPEN) || return text
        script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN)
        io = String::Builder.new(bytes.size)
        pos = 0
        while comment
          if script && script < comment
            stop = AsciiBytes.index_ci(bytes, SCRIPT_CLOSE, script) || bytes.size
            comment = AsciiBytes.index_ci(bytes, COMMENT_OPEN, stop) if comment < stop
            script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN, stop)
            next
          end
          io.write(bytes[pos, comment - pos])
          # `<!-->` opens and closes at once.
          pos = AsciiBytes.index_ci(bytes, COMMENT_CLOSE, comment + 2).try(&.+(3)) || bytes.size
          comment = AsciiBytes.index_ci(bytes, COMMENT_OPEN, pos)
          script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN, pos) if script && script < pos
        end
        io.write(bytes[pos, bytes.size - pos])
        io.to_s
      end

      # An HTML page without its scripts, one that never closes running to the end.
      def self.without_scripts(text : String) : String
        without(text, SCRIPT_OPEN, SCRIPT_CLOSE) { text.bytesize }
      end

      # A page without its samples of code.
      def self.without_samples(text : String) : String
        without(text, "<code".to_slice, "</code".to_slice) { nil }
      end

      # A page without the markup that a `<textarea>` or an `<xmp>` shows as text: the code to embed something.
      # One that never closes is left as it is.
      def self.without_shown(text : String) : String
        text = without(text, "<textarea".to_slice, "</textarea".to_slice) { nil }
        without(text, "<xmp".to_slice, "</xmp".to_slice) { nil }
      end

      # What of a page a browser reads as markup.
      def self.markup(text : String) : String
        without_shown(without_scripts(without_comments(text)))
      end

      # `text` without what is between each `open` and the next `close`. The block says where one that has no
      # `close` ends. A script is stepped over whole: jQuery makes a `$("<textarea>")` to copy from.
      private def self.without(text : String, open : Bytes, close : Bytes, & : -> Int32?) : String
        bytes = text.to_slice
        at = AsciiBytes.index_ci(bytes, open) || return text
        script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN) unless open == SCRIPT_OPEN
        io = String::Builder.new(bytes.size)
        pos = 0
        while at
          if script && script < at
            stop = AsciiBytes.index_ci(bytes, SCRIPT_CLOSE, script) || bytes.size
            at = AsciiBytes.index_ci(bytes, open, stop) if at < stop
            script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN, stop)
            next
          end
          stop = AsciiBytes.index_ci(bytes, close, at) || yield || break
          io.write(bytes[pos, at - pos])
          pos = stop
          at = AsciiBytes.index_ci(bytes, open, pos)
          script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN, pos) if script && script < pos
        end
        io.write(bytes[pos, bytes.size - pos])
        io.to_s
      end
    end
  end
end
