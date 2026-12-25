require "./markup"
require "../utf8"

module Gori
  module Authorize
    # A page with nothing to read that only sends the browser on: a script that sets `location`, goes
    # back or closes the window, a meta refresh, or a form that posts itself to an identity provider.
    # It is a redirect that answers 200.
    struct Bounce
      MAX = 16 * 1024
      # "If you are not redirected, click here."
      TEXT_MAX = 160

      # Tags of a page with something in it.
      CONTENT = {"<img", "<table", "<iframe", "<embed", "<object", "<video", "<audio", "<canvas", "<svg",
                 "<textarea", "<select", "<li"}.map(&.to_slice)

      MOVES  = Utf8.tolerant(/\blocation(?:\.href)?\s*=\s*["'`]([^"'`]{0,2048})|\blocation\.(?:replace|assign)\s*\(\s*["'`]([^"'`]{0,2048})/)
      LEAVES = Utf8.tolerant(/\blocation(?:\.href)?\s*=[^=]|\blocation\.(?:replace|assign)\s*\(|\bhistory\.(?:back|go)\s*\(|\b(?:window|self|top|parent|opener)\.close\s*\(/)
      # A name given to a function, or an event it waits for: `function goList() {`, `back = () => {`,
      # `btn.onclick = function() {`, `on("click", function() {`. Its body runs when somebody calls it.
      NAMED  = Utf8.tolerant(/\bfunction\s+([\w$]+)\s*\([^)]*\)\s*\{|([\w$]+)\s*[=:]\s*(?:async\s+)?(?:function\b[^({]*\([^)]*\)|\([^)]*\)\s*=>)\s*\{|["'](click|submit|change|keyup|keydown|keypress|touchstart|touchend)["']\s*,\s*(?:function\b[^({]*\([^)]*\)|\([^)]*\)\s*=>)\s*\{/)
      ONLOAD = Utf8.tolerant(/\bonload\s*=\s*("[^"]*"|'[^']*')/i)
      # A page that asks for itself again after this many seconds is being kept up to date, or logs an
      # idle reader out.
      DELAY   = Utf8.tolerant(/\bcontent\s*=\s*["']?\s*(\d+)/i)
      IDLE    = 10
      VISIBLE = Utf8.tolerant(/\A<input\b(?!.*\btype\s*=\s*["']?(?:hidden|submit|button|image|reset)\b)/im)
      RELOADS = Utf8.tolerant(/\blocation\.reload\s*\(/)
      REFRESH = Utf8.tolerant(/\bhttp-equiv\s*=\s*["']?refresh\b/i)
      URL     = Utf8.tolerant(/;\s*(?:url\s*=\s*)?["']?([^"'\s>;][^"'>]{0,2048})/i)
      # A SAML or WS-Federation request, or its RelayState, in a form that posts itself.
      SIGN_IN_FORM = Utf8.tolerant(/\bname\s*=\s*["']?(?:SAMLRequest|RelayState|wresult|wctx)\b/i)
      SUBMITS      = Utf8.tolerant(/\.submit\s*\(/)

      # Where to, when the page says it in so many words.
      getter target : String?
      # Back to the page itself.
      getter? reload : Bool
      # To an identity provider.
      getter? sign_in : Bool
      # What it says on the way: the text of the page and of its scripts.
      getter said : String

      def initialize(@target, @reload, @sign_in, @said)
      end

      def self.read(body : Bytes?) : Bounce?
        return nil if body.nil? || body.size > MAX || !Markup.page?(body)
        text, scripts, tags = IO::Memory.new, IO::Memory.new, IO::Memory.new
        shown = 0
        Markup.each(body) do |part, bytes|
          case part
          in .tag?
            return nil if CONTENT.any? { |name| Markup.named?(bytes, name) } || field?(bytes)
            tags.write(bytes)
            tags << '\n'
          in .text?
            text.write(bytes)
            return nil if (shown += bytes.count { |b| !AsciiBytes.whitespace?(b) }) > TEXT_MAX
          in .script?
            scripts.write(bytes)
            scripts << '\n'
          in .title?, .unseen?
          end
        end
        of(Utf8.text(text.to_slice), Utf8.text(scripts.to_slice), Utf8.text(tags.to_slice))
      end

      # A field to fill in or to read.
      private def self.field?(tag : Bytes) : Bool
        Markup.named?(tag, "<input".to_slice) && VISIBLE.matches?(Utf8.text(tag))
      end

      private def self.refresh_in(tags : String) : String?
        tag = tags.each_line.find { |line| REFRESH.matches?(line) } || return nil
        delay = DELAY.match(tag).try(&.[1].to_i?) || 0
        tag if delay < IDLE
      end

      # `code` without the bodies of functions that nothing in the page calls as it loads.
      private def self.at_once(code : String, tags : String) : String
        started = ONLOAD.match(tags).try(&.[1]) || ""
        named = Hash(String, Int32).new(0)
        code.scan(WORD) { |word| named[word[0]] += 1 }
        ends = closing(code.to_slice)
        done = from = 0
        String.build do |kept|
          while body = NAMED.match_at_byte_index(code, from)
            name = body[1]? || body[2]?
            brace = body.byte_end(0) - 1
            if name && (name == "onload" || named[name] > 1 || started.includes?(name))
              from = brace + 1
            else
              kept.write(code.to_slice[done, body.byte_begin(0) - done])
              kept << '\n'
              done = from = ends[brace]? || code.bytesize
            end
          end
          kept.write(code.to_slice[done..])
        end
      end

      # Not the `back` of `history.back()`.
      WORD = Utf8.tolerant(/(?<![\w$.])[\w$]+/)

      # Where each block of `code` ends, by where it opens.
      private def self.closing(code : Bytes) : Hash(Int32, Int32)
        ends = {} of Int32 => Int32
        open = [] of Int32
        code.each_with_index do |byte, i|
          case byte
          when 0x7b_u8 then open << i                                   # {
          when 0x7d_u8 then open.pop?.try { |from| ends[from] = i + 1 } # }
          end
        end
        ends
      end

      private def self.of(text : String, scripts : String, tags : String) : Bounce?
        return nil if scripts.includes?("\":") # data for whoever comes next
        said = "#{text}\n#{scripts}"
        scripts = at_once(scripts, tags) if LEAVES.matches?(scripts) || RELOADS.matches?(scripts)
        if move = MOVES.match(scripts)
          new(move[1]? || move[2]?, false, false, said)
        elsif refresh = refresh_in(tags)
          target = URL.match(refresh).try(&.[1])
          new(target, target.nil?, false, said)
        elsif SIGN_IN_FORM.matches?(tags) && (SUBMITS.matches?(scripts) || SUBMITS.matches?(tags))
          new(nil, false, true, said)
        elsif RELOADS.matches?(scripts)
          new(nil, true, false, said)
        elsif LEAVES.matches?(scripts)
          new(nil, false, false, said)
        end
      end
    end
  end
end
