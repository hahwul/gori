module Gori
  module Dom
    # One frame of a page's stack, as Chromium and Firefox/Safari spell it.
    record Frame, function : String, url : String, line : Int32, column : Int32 do
      # `render  https://app.test/app.js:4:58`, the stored form; `Stack.frames` reads it back.
      def to_s(io : IO) : Nil
        io << function << '\t' << url << ':' << line << ':' << column
      end

      # The script and place without the query a cache buster changes on every load: what groups
      # one call site's reports.
      def location : String
        "#{url.partition('#')[0].partition('?')[0]}:#{line}:#{column}"
      end
    end

    module Stack
      # `    at render (https://a.test/app.js:4:58)`, `    at https://a.test/app.js:4:58`, and
      # `render@https://a.test/app.js:4:58`. The URL runs up to the last two numbers, since one
      # holds colons of its own. Chromium's numbers are matched first and on their own: a page
      # writes these lines, and one pattern for the whole line went back to the start of the URL
      # for every ` (http:` in it.
      private CHROMIUM      = /\A\s*at (?:(.*?) \()?((?:https?|blob|data|file|chrome-extension|moz-extension|webpack[\w-]*):)/
      private CHROMIUM_TAIL = /:(\d{1,9}):(\d{1,9})\)?\s*\z/
      private GECKO         = /\A([^@]*)@((?:https?|blob|data|file|moz-extension|webpack[\w-]*):.*):(\d{1,9}):(\d{1,9})\s*\z/
      private STORED        = /\A([^\t]*)\t(.*):(\d{1,9}):(\d{1,9})\z/

      # The frames of `text` that name a script, in call order. A native or anonymous frame has
      # no place to open, so it is left out.
      def self.frames(text : String) : Array(Frame)
        text.each_line.compact_map { |line| frame(line) }.to_a
      end

      private def self.frame(line : String) : Frame?
        if m = STORED.match(line)
          return build(m[1], m[2], m[3], m[4])
        end
        if at = CHROMIUM_TAIL.match(line)
          m = CHROMIUM.match(at.pre_match)
          return build(m[1]?, m[2] + m.post_match, at[1], at[2]) if m
        end
        m = GECKO.match(line) || return nil
        build(m[1], m[2], m[3], m[4])
      end

      private def self.build(function : String?, url : String, line : String, column : String) : Frame
        Frame.new((function || "").gsub('\t', ' ').strip, url, line.to_i, column.to_i)
      end
    end
  end
end
