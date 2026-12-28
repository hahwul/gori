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
        bytes = text.to_slice
        script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN) || return text
        io = String::Builder.new(bytes.size)
        pos = 0
        while script
          io.write(bytes[pos, script - pos])
          pos = AsciiBytes.index_ci(bytes, SCRIPT_CLOSE, script) || bytes.size
          script = AsciiBytes.index_ci(bytes, SCRIPT_OPEN, pos)
        end
        io.write(bytes[pos, bytes.size - pos])
        io.to_s
      end
    end
  end
end
