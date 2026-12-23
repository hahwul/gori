require "html"
require "../ascii_bytes"
require "./csp"

module Gori
  module Dom
    # Where the page script goes in an HTML document. Bytes throughout: a page is not guaranteed
    # to be valid in the encoding it declares, and nothing but the insertion may change (P7).
    #
    # The script has to be the first one to run, so it goes at the start of `<head>`: after the
    # doctype, comments, `<html>` and `<head>` tags when they are there, and at the very start
    # when they are not. A parser given a script before any `<head>` opens the head for it.
    module Markup
      # How far a page's own `<meta>` policy and charset are looked for. Both belong in the head.
      HEAD_SCAN = 256 * 1024
      # A browser reads a `<meta charset>` only from the first bytes of the document (WHATWG HTML
      # §13.2.3.2), and the script is longer than that.
      CHARSET_SCAN = 1024

      private RAW_TEXT = {"script", "style", "title", "noscript", "template", "textarea"}

      private record Attribute, name : String, from : Int32, to : Int32, quoted : Bool = false
      private record Tag, name : String, from : Int32, to : Int32, attributes : Array(Attribute)

      # `body` with `tag` inserted, and each `<meta>` policy in its head passed through the block.
      # `declared` says the response head already names the charset.
      def self.inject(body : Bytes, tag : String, *, declared : Bool, & : String -> String) : Bytes
        at = insertion_point(body)
        io = IO::Memory.new(body.size + tag.bytesize + 64)
        io.write(body[0, at])
        if !declared && !bom?(body) && (charset = meta_charset(body, at))
          io << %(<meta charset="#{charset}">)
        end
        io << tag
        pos = at
        each_policy(body, at) do |value|
          text = String.new(body[value.from, value.to - value.from])
          next unless text.valid_encoding?
          policy = HTML.unescape(text)
          edited = yield policy
          next if edited == policy
          io.write(body[pos, value.from - pos])
          HTML.escape(edited, io)
          pos = value.to
        end
        io.write(body[pos..])
        io.to_slice
      end

      private def self.bom?(body : Bytes) : Bool
        body.size >= 3 && body[0] == 0xef && body[1] == 0xbb && body[2] == 0xbf
      end

      # Whether the bytes are in an encoding an ASCII insertion would corrupt.
      def self.wide?(body : Bytes) : Bool
        return false if body.size < 2
        (body[0] == 0xff && body[1] == 0xfe) || (body[0] == 0xfe && body[1] == 0xff)
      end

      protected def self.insertion_point(body : Bytes) : Int32
        at = bom?(body) ? 3 : 0
        pos = at
        opened = nil.as(String?)
        loop do
          pos = skip_space(body, pos)
          break unless pos < body.size && body[pos] == '<'.ord
          if comment = comment_end(body, pos)
            pos = comment
            # A comment before the doctype must not separate the script from it: a script ahead
            # of the doctype puts the page in quirks mode.
            at = pos
          elsif body[pos + 1]?.in?('!'.ord, '?'.ord)
            pos = at = after(body, '>'.ord.to_u8, pos) || break
          elsif (tag = read_tag(window(body, HEAD_SCAN), pos)) && tag.name.in?("html", "head") && tag.name != opened
            opened = tag.name
            pos = at = tag.to
            break if opened == "head"
          else
            break
          end
        end
        at
      end

      # The charset a `<meta>` names within reach of a browser's own prescan.
      private def self.meta_charset(body : Bytes, at : Int32) : String?
        each_tag(body, at, CHARSET_SCAN) do |tag|
          next unless tag.name == "meta"
          tag.attributes.each do |attr|
            text = String.new(body[attr.from, attr.to - attr.from]).scrub
            name = case attr.name
                   when "charset" then text.strip
                   when "content" then text[/charset\s*=\s*["']?\s*([^\s"';]+)/i, 1]?
                   end
            return name if name && name.matches?(/\A[A-Za-z0-9_.:\-]{1,40}\z/)
          end
        end
        nil
      end

      # The `content` value of every `<meta http-equiv="Content-Security-Policy">` in the head.
      private def self.each_policy(body : Bytes, at : Int32, & : Attribute ->) : Nil
        each_tag(body, at, HEAD_SCAN) do |tag|
          next unless tag.name == "meta"
          equiv = tag.attributes.find(&.name.==("http-equiv")) || next
          next unless String.new(body[equiv.from, equiv.to - equiv.from]).compare("content-security-policy", case_insensitive: true) == 0
          # An unquoted value holds one word, and the edit adds spaces.
          tag.attributes.find { |a| a.name == "content" && a.quoted }.try { |content| yield content }
        end
      end

      # The start tags from `at` to the end of the head, with what is inside a script, a style or
      # a comment skipped: markup written there is text. Nothing past `limit` is read.
      #
      # A tag that never closes ends the scan, since the rest of the document is inside it. Going
      # on to the next `<` would read that rest again for each one, and this runs on the proxy's
      # one thread (P6).
      private def self.each_tag(body : Bytes, at : Int32, limit : Int32, & : Tag ->) : Nil
        body = window(body, limit)
        pos = at
        while pos < body.size && (open = body.index('<'.ord.to_u8, pos))
          if comment = comment_end(body, open)
            pos = comment
          elsif tag_opens?(body, open)
            tag = read_tag(body, open) || return
            return if tag.name.in?("body", "/head")
            yield tag
            pos = RAW_TEXT.includes?(tag.name) ? (closing(body, tag.name, tag.to) || return) : tag.to
          else
            pos = open + 1
          end
        end
      end

      private def self.window(body : Bytes, limit : Int32) : Bytes
        body[0, Math.min(limit, body.size)]
      end

      private def self.tag_opens?(body : Bytes, at : Int32) : Bool
        first = body[body[at + 1]? == '/'.ord ? at + 2 : at + 1]?
        !!first.try(&.unsafe_chr.ascii_letter?)
      end

      private def self.comment_end(body : Bytes, at : Int32) : Int32?
        return nil unless body.size >= at + 4 && body[at, 4] == "<!--".to_slice
        pos = at + 2 # `<!-->` and `<!--->` are whole comments
        while dash = body.index('-'.ord.to_u8, pos)
          return dash + 3 if body.size >= dash + 3 && body[dash, 3] == "-->".to_slice
          return dash + 4 if body.size >= dash + 4 && body[dash, 4] == "--!>".to_slice && dash >= at + 4
          pos = dash + 1
        end
        body.size
      end

      # Where `</name` closes, at or after `from`.
      private def self.closing(body : Bytes, name : String, from : Int32) : Int32?
        pos = from
        while open = body.index('<'.ord.to_u8, pos)
          return open if body[open + 1]? == '/'.ord && open + 2 + name.bytesize <= body.size && AsciiBytes.range_eq_ci?(body, open + 2, open + 2 + name.bytesize, name.to_slice)
          pos = open + 1
        end
        nil
      end

      # One start or end tag, its attribute values as byte ranges. nil when `at` opens no tag or
      # the tag never closes.
      private def self.read_tag(body : Bytes, at : Int32) : Tag?
        return nil unless tag_opens?(body, at)
        pos = skip(body, at + 2) { |b| !space?(b) && b != '>'.ord && b != '/'.ord }
        name = String.new(body[at + 1, pos - at - 1]).downcase
        attributes = [] of Attribute
        loop do
          pos = skip(body, pos) { |c| space?(c) || c == '/'.ord }
          b = body[pos]? || return nil
          return Tag.new(name, at, pos + 1, attributes) if b == '>'.ord
          attribute, pos = read_attribute(body, pos) || return nil
          attributes << attribute
        end
      end

      private def self.read_attribute(body : Bytes, pos : Int32) : {Attribute, Int32}?
        start = pos
        pos += 1 # a name may begin with `=` (WHATWG HTML §13.2.5.32)
        pos = skip(body, pos) { |b| !space?(b) && b != '='.ord && b != '>'.ord && b != '/'.ord }
        name = String.new(body[start, pos - start]).downcase
        eq = skip_space(body, pos)
        return {Attribute.new(name, pos, pos), pos} unless body[eq]? == '='.ord
        pos = skip_space(body, eq + 1)
        quote = body[pos]?
        if quote.in?('"'.ord, '\''.ord) && quote
          stop = body.index(quote, pos + 1) || return nil
          return {Attribute.new(name, pos + 1, stop, true), stop + 1}
        end
        start = pos
        pos = skip(body, pos) { |b| !space?(b) && b != '>'.ord }
        {Attribute.new(name, start, pos), pos}
      end

      private def self.after(body : Bytes, byte : UInt8, from : Int32) : Int32?
        body.index(byte, from).try(&.+(1))
      end

      private def self.skip_space(body : Bytes, pos : Int32) : Int32
        skip(body, pos) { |b| space?(b) }
      end

      # The first position at or after `pos` the block refuses.
      private def self.skip(body : Bytes, pos : Int32, & : UInt8 -> Bool) : Int32
        while (b = body[pos]?) && yield b
          pos += 1
        end
        pos
      end

      private def self.space?(b : UInt8) : Bool
        b == 0x20 || (0x09 <= b <= 0x0d && b != 0x0b)
      end
    end
  end
end
