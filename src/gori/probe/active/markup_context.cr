require "html"
require "uri"
require "../../ascii_bytes"
require "../../utf8"
require "./js_names"
require "../passive/js_scan"

module Gori
  module Probe
    module Active
      # Where a byte of an HTML page stands, for a rule that asks what a value could do there. One walk
      # over the page as a browser's tokenizer reads it: tags with their attributes, comments, and the
      # elements whose content is no markup. A script is lexed by `JsScan`, once each.
      module MarkupContext
        enum Kind
          Text      # between two tags
          Attribute # in the value of an attribute, `quote` around it (nil without one)
          Link      # at the start of an attribute that a browser follows (`<a href="…">`)
          RawText   # in the text of a `<textarea>`, a `<title>`, a style sheet or a data block
          Quoted    # in a string of a script or of an `on…` attribute, `quote` around it
          Address   # at the start of a string that a script goes to (`location.href = "…"`)
          Code      # in a script, outside of its strings
          Nowhere   # in a comment, in a name
        end

        # `handler`: the script is an attribute's, so what a browser runs is its value with the character
        # references decoded, with `around` as the quote of the attribute. `url`: it is a `javascript:` address,
        # and percent-decoded as well. `ng`: the attribute is a directive of AngularJS, which fills in a `{{…}}`
        # there too.
        record Place, kind : Kind, quote : Char? = nil, handler : Bool = false, url : Bool = false, around : Char? = nil, ng : Bool = false do
          # In an attribute without quotes, which a space ends.
          def bare? : Bool
            quote.nil? && (kind.attribute? || kind.link?)
          end
        end

        NOWHERE = Place.new(Kind::Nowhere)

        # Elements whose content holds no tags, `<noscript>` where scripts run.
        RAW_TEXT = {"script", "style", "textarea", "title", "xmp", "iframe", "noembed", "noframes", "noscript"}

        # The attributes a `javascript:` address runs from, by element.
        LINKS = {
          "a" => {"href", "xlink:href"}, "area" => {"href", ""}, "form" => {"action", ""},
          "button" => {"formaction", ""}, "input" => {"formaction", ""}, "iframe" => {"src", ""},
          "frame" => {"src", ""}, "embed" => {"src", ""}, "object" => {"data", ""},
        }

        # What stands in front of a string that the page is sent to: `location` or the window's, not a field
        # (`filters.location`). The first two groups are names that a script may have for itself.
        GOES_TO = Utf8.tolerant(/(?:(?<![\w$.])(?:(?:window|document|globalThis)\.)+location\s*=|(?<![\w$.])(?:(?:window|document|globalThis|self|top|parent|opener)\.)*location(?:\.href\s*=|\.(?:assign|replace)\s*\()|(?<![\w$.])(self|top|parent|opener)\.location\s*=|(?:^|[;{}):?\n]|&&|\|\||[&|?:]\s*\(|=>|\b(?:else|return|void)\b\s*\(?)\s*(location)\s*=|(?<![\w$.])window\.open\s*\()\s*["'`]\z/)

        # An attribute that is a script, and not one that starts alike (`only`, `online`), or an expression of
        # Alpine, of a Vue template in the page or of AngularJS, which run it.
        HANDLER = Utf8.tolerant(/\A(?:on(?!line\z|going\z|board)[a-z]{3,}|[@:][a-z][\w.:-]*|x-(?:data|init|show|bind|on|text|html|model|effect|for|if)(?:[:.][\w.:-]+)?|v-(?:bind|on|if|else-if|show|html|text|model|for)(?:[:.][\w.:\[\]-]+)?|(?:data-|x-)?ng-(?:init|click|change|submit|if|show|hide|repeat|model|class|style|bind|value|options|disabled))\z/)

        # How much code in front of a place `GOES_TO` reads.
        BEFORE = 96

        # The places of `offsets`, which are in ascending order.
        def self.places(page : String, offsets : Array(Int32)) : Array(Place)
          Walk.new(page, offsets).run
        end

        # `places`, each with the start tags of the elements it stands in, the outermost first, and for a value
        # of an attribute that of its own tag. Without that of the raw text it is in.
        def self.within(page : String, offsets : Array(Int32)) : Array({Place, Array(String)})
          walk = Around.new(page, offsets)
          walk.run.zip(walk.around)
        end

        # `offsets` are bytes of `js` that are no white space, in ascending order.
        def self.script_places(js : String, offsets : Array(Int32)) : Array(Place)
          code, kept, literals = Passive::JsScan.literals(js)
          code_bytes, kept_bytes = code.to_slice, kept.to_slice
          open = [] of Passive::JsScan::Literal
          seen = 0
          own = {} of String => JsNames
          offsets.map do |at|
            while (literal = literals[seen]?) && literal.from < at
              open << literal
              seen += 1
            end
            # They nest, in the `${…}` of a template.
            open.reject!(&.to.<=(at))
            inside = open.last?.try(&.quote)
            next NOWHERE if kept_bytes[at] == 0x20_u8 || inside == '/' # a comment, a regex
            next Place.new(Kind::Code) unless inside && code_bytes[at] == 0x20_u8
            starts = open.last.from == at - 1 && goes_to?(code, at, own)
            Place.new(starts ? Kind::Address : Kind::Quoted, inside)
          end
        end

        # Whether the page is sent to the string that starts at `at`.
        private def self.goes_to?(code : String, at : Int32, own : Hash(String, JsNames)) : Bool
          from = {at - BEFORE, 0}.max
          m = GOES_TO.match(Utf8.text(code.to_slice[from, at - from])) || return false
          name = m[1]? || m[2]? || return true
          !own.put_if_absent(name) { JsNames.new(code, name) }.own?(at)
        end

        # One pass over a page.
        private class Walk
          def initialize(page : String, @offsets : Array(Int32))
            @page = page.to_slice
            @found = Array(Place).new(@offsets.size)
            # How many `<svg>` and `<math>` are open, where a `<title>` holds markup and a `<title/>` is a whole element.
            @foreign = 0
          end

          def run : Array(Place)
            pos = 0
            while @found.size < @offsets.size
              open = @page.index('<'.ord.to_u8, pos) || @page.size
              fill(open, Place.new(Kind::Text))
              break if open >= @page.size
              pos = markup(open)
            end
            fill(Int32::MAX, NOWHERE)
            @found
          end

          # Every offset below `stop` that has no place yet is at `place`.
          private def fill(stop : Int32, place : Place) : Nil
            while (at = @offsets[@found.size]?) && at < stop
              @found << place
            end
          end

          private def markup(open : Int32) : Int32
            following = @page[open + 1]?.try(&.unsafe_chr)
            case following
            when '!', '?', '/'
              @foreign -= 1 if @foreign > 0 && following == '/' && foreign?(name_at(open + 2))
              comment = @page.size - open >= 4 && AsciiBytes.at?(@page, open, "<!--".to_slice)
              close = comment ? "-->" : ">"
              # `<!-->` is a whole one.
              stop = AsciiBytes.index(@page, close.to_slice, open + 2).try(&.+(close.bytesize)) || @page.size
              fill(stop, NOWHERE)
              stop
            when .try(&.ascii_letter?)
              element(open + 1)
            else
              fill(open + 1, Place.new(Kind::Text))
              open + 1
            end
          end

          private def element(from : Int32) : Int32
            stop = name_end(from)
            name = String.new(@page[from, stop - from]).downcase
            fill(stop, NOWHERE)
            pos, type = attributes(name, stop)
            whole = @page[pos - 1]? == '>'.ord && @page[pos - 2] == '/'.ord
            @foreign += 1 if foreign?(name) && !whole
            return pos if !RAW_TEXT.includes?(name) || (@foreign > 0 && (whole || name == "title"))
            close = AsciiBytes.index_ci(@page, "</#{name}".to_slice, pos) || @page.size
            name == "script" && type ? script(pos, close) : fill(close, Place.new(Kind::RawText))
            close
          end

          private def foreign?(name : String) : Bool
            name.in?("svg", "math")
          end

          private def name_at(from : Int32) : String
            String.new(@page[from, name_end(from) - from]).downcase
          end

          # Past the tag's `>`, and whether a script element with these attributes is code.
          private def attributes(element : String, pos : Int32) : {Int32, Bool}
            code = true
            loop do
              pos = skip(pos) { |b| AsciiBytes.whitespace?(b) || b == '/'.ord }
              break if pos >= @page.size
              if @page[pos] == '>'.ord
                pos += 1
                break
              end
              from = pos
              # A name may start with `=`.
              pos = skip(pos + 1) { |b| !AsciiBytes.whitespace?(b) && !b.unsafe_chr.in?('=', '>', '/') }
              name = String.new(@page[from, pos - from]).downcase
              fill(pos, NOWHERE)
              at = skip(pos) { |b| AsciiBytes.whitespace?(b) }
              next unless @page[at]? == '='.ord
              from, stop, quote = value_at(skip(at + 1) { |b| AsciiBytes.whitespace?(b) })
              fill(from, NOWHERE)
              value(element, name, from, stop, quote)
              code = code_type?(@page[from, stop - from]) if name == "type"
              pos = quote ? stop + 1 : stop
            end
            pos = {pos, @page.size}.min
            fill(pos, NOWHERE)
            {pos, code}
          end

          private def value_at(at : Int32) : {Int32, Int32, Char?}
            quote = @page[at]?.try(&.unsafe_chr)
            if quote && quote.in?('"', '\'')
              return {at + 1, @page.index(quote.ord.to_u8, at + 1) || @page.size, quote}
            end
            {at, skip(at) { |b| !AsciiBytes.whitespace?(b) && b != '>'.ord }, nil}
          end

          # The offsets in one attribute's value. A script is lexed once for all of them.
          private def value(element : String, name : String, from : Int32, stop : Int32, quote : Char?) : Nil
            handler = HANDLER.matches?(name)
            plain = Place.new(Kind::Attribute, quote)
            return fill(stop, plain) unless handler || LINKS[element]?.try(&.includes?(name))
            inside = waiting(stop, from)
            return if inside.empty?
            text, at = decoded(@page[from, stop - from], inside) { |piece| HTML.unescape(piece) }
            return running(text, at, quote, url: false, ng: name.includes?("ng-")) if handler
            link(text, at, quote, plain)
          end

          private def link(text : String, at : Array(Int32), quote : Char?, plain : Place) : Nil
            blank = text.bytesize - text.lstrip.bytesize
            scheme = SCRIPT_LINK.match(text).try(&.byte_end(0)) || Int32::MAX
            code = at.select(&.>=(scheme))
            (at.size - code.size).times { |i| @found << (at[i] <= blank ? Place.new(Kind::Link, quote) : plain) }
            return if code.empty?
            js, inside = decoded(text.to_slice[scheme..], code.map(&.-(scheme))) { |piece| URI.decode(piece).scrub }
            running(js, inside, quote, url: true)
          end

          private def running(js : String, at : Array(Int32), quote : Char?, url : Bool, ng : Bool = false) : Nil
            MarkupContext.script_places(js, at).each { |place| @found << place.copy_with(handler: true, url: url, around: quote, ng: ng) }
          end

          # `text` put through the block in pieces that end at `cuts`, and where those are in what that gives.
          private def decoded(text : Bytes, cuts : Array(Int32), & : String -> String) : {String, Array(Int32)}
            from, at = 0, [] of Int32
            whole = String.build do |io|
              (cuts + [text.size]).each do |cut|
                io << yield Utf8.text(text[from, cut - from])
                at << io.bytesize
                from = cut
              end
            end
            at.pop
            {whole, at}
          end

          # The offsets below `stop` that have no place yet, counted from `from`.
          private def waiting(stop : Int32, from : Int32) : Array(Int32)
            (@found.size...@offsets.size).each.map { |i| @offsets[i] }.take_while(&.<(stop)).map(&.-(from)).to_a
          end

          SCRIPT_LINK = Utf8.tolerant(/\A\s*javascript:/i)

          private def script(from : Int32, stop : Int32) : Nil
            inside = waiting(stop, from)
            @found.concat(MarkupContext.script_places(String.new(@page[from, stop - from]), inside)) unless inside.empty?
          end

          # A script whose type is no script's (`application/ld+json`, a template) runs nothing.
          private def code_type?(type : Bytes) : Bool
            text = String.new(type).scrub.strip.downcase
            text.empty? || text == "module" || text.includes?("javascript") || text.includes?("ecmascript") || text.includes?("babel")
          end

          private def name_end(from : Int32) : Int32
            skip(from) { |b| !AsciiBytes.whitespace?(b) && !b.unsafe_chr.in?('>', '/') }
          end

          # The first position from `pos` on whose byte the block does not take.
          private def skip(pos : Int32, & : UInt8 -> Bool) : Int32
            while (b = @page[pos]?) && yield b
              pos += 1
            end
            pos
          end
        end

        # A walk that keeps the elements which are open at each offset.
        private class Around < Walk
          # As deep as a browser nests them.
          MAX_DEPTH = 512
          VOID      = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}

          getter around = [] of Array(String)
          @open = [] of {String, String}
          # How many of each name are open: a page may close many more than it opens.
          @named = Hash(String, Int32).new(0)
          # Where the start tag that was read last ends, which its text may follow in the same step.
          @tag_end = 0

          private def fill(stop : Int32, place : Place) : Nil
            super
            while @around.size < @found.size
              @around << @open.map(&.[1])
            end
          end

          private def markup(open : Int32) : Int32
            first = @found.size
            stop = super
            own_tag(first, open)
            if @page[open + 1]? == '/'.ord
              close(name_at(open + 2))
            elsif @page[open + 1]?.try(&.unsafe_chr.ascii_letter?)
              name = name_at(open + 1)
              unless VOID.includes?(name) || RAW_TEXT.includes?(name) || @open.size >= MAX_DEPTH
                @open << {name, String.new(@page[open, stop - open])}
                @named[name] += 1
              end
            end
            stop
          end

          private def attributes(element : String, pos : Int32) : {Int32, Bool}
            read = super
            @tag_end = read[0]
            read
          end

          private def own_tag(first : Int32, open : Int32) : Nil
            inside = (first...@found.size).select { |i| @found[i].kind.attribute? || @found[i].kind.link? || @found[i].ng }
            return if inside.empty?
            tag = String.new(@page[open, @tag_end - open])
            inside.each { |i| @around[i] << tag }
          end

          private def close(name : String) : Nil
            return if @named[name] == 0
            loop do
              last = @open.pop[0]
              @named[last] -= 1
              break if last == name
            end
          end
        end
      end
    end
  end
end
