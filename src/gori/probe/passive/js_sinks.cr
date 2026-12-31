require "./js_scan"
require "./js_flow"

module Gori
  module Probe
    module Passive
      # The sinks that a pattern alone does not tell: what `setAttribute(…)`, `.attr(…)`, `.src=` or `.append(…)`
      # does with its value depends on the name of the attribute, or on what it is called on. Everything here
      # is asked only of a sink that has a source near it.
      module JsScan
        # What the patterns of `sinks` call such a sink, until `named_sink` says what it is.
        ATTRIBUTE = "attribute"
        PROPERTY  = "property"

        SRCDOC      = "iframe.srcdoc"
        HANDLER     = "event handler attribute"
        LINK        = "link or form address"
        SCRIPT_SRC  = "script.src"
        FRAME_SRC   = "iframe.src"
        SCRIPT_TEXT = "script text"
        IMPORT      = "import()"
        JQUERY_CALL = "jQuery()"
        JQUERY_ADD  = "jQuery insertion of a variable"

        # Those that an `e.data` says nothing of: what a renderer walks through is called that as well
        # (`h("a",{href:e.data.uri})`), and so is an answer.
        NO_MESSAGE = {LINK, JQUERY_CALL, JQUERY_ADD}

        # The label of the sink matched at [from, to), or nil when it is none after all.
        private def self.named_sink(code : String, twin : Twin?, label : String, from : Int32, to : Int32, text : String) : String?
          bytes = code.to_slice
          case label
          when JQUERY_INSERT then twin.try { |both| jquery_insert(bytes, both, label, from, to, text) }
          when NAV_ASSIGN    then label unless own_location?(bytes, from, text)
          when ATTRIBUTE     then twin.try { |both| attribute_sink(bytes, both, from, to) }
          when PROPERTY      then twin.try { |both| property_sink(bytes, both, from, to, text) }
          when INSERT_HTML   then twin.try { |both| label if both.text_at(from, to - from).includes?("insertHTML") }
          when JQUERY_CALL   then label if text.starts_with?("jQuery") || dollar_jquery?(code)
          else                    label
          end
        end

        private def self.jquery_insert(bytes : Bytes, twin : Twin, label : String, from : Int32, to : Int32, text : String) : String?
          markup = !text.starts_with?('.') || text.starts_with?(".replaceWith")
          return label if markup && JsScan.markup_literal.matches?(twin.text_at(to, MARKUP_WINDOW))
          JQUERY_ADD if jquery_set?(bytes, from, to)
        end

        private def self.dollar_jquery?(code : String) : Bool
          JsScan.dollar_used.matches?(code) && !JsScan.dollar_made.matches?(code)
        end

        class_getter attribute_name : Regex { Utf8.tolerant(/[(,]\s*["'`]([\w:.\-]+)["'`]\s*,\z/) }

        private def self.attribute_sink(bytes : Bytes, twin : Twin, from : Int32, to : Int32) : String?
          name = JsScan.attribute_name.match(twin.text_at(from, to - from)).try(&.[1].downcase) || return
          case name
          when "srcdoc"                                     then SRCDOC
          when .starts_with?("on")                          then HANDLER
          when "href", "xlink:href", "action", "formaction" then LINK
          when "src"                                        then loader(bytes, twin, from)
          end
        end

        private def self.property_sink(bytes : Bytes, twin : Twin, from : Int32, to : Int32, text : String) : String?
          case text
          when .starts_with?(".src")
            loader(bytes, twin, from)
          when .starts_with?(".text"), .starts_with?(".inner")
            SCRIPT_TEXT if loader(bytes, twin, from, named: false) == SCRIPT_SRC
          else
            LINK unless word_before?(bytes, 0, from, LOCATION) || taken_apart_later?(bytes, from, to)
          end
        end

        LOCATION = "location".to_slice

        # Is the element whose member begins at `dot` a script or a frame, by what it was made as or looked up with, or
        # else by its name?
        private def self.loader(bytes : Bytes, twin : Twin, dot : Int32, *, named = true) : String?
          stop = skip_space_back(bytes, dot, 0)
          start = path_start(bytes, stop, 0)
          if start == stop # `document.getElementById("preview-frame").src`
            from = {stop - ELEMENT_SPAN, 0}.max
            return element_kind(JsScan.looked_up.match(twin.text_at(from, stop - from)).try(&.[1]))
          end
          name = String.new(bytes[start, stop - start])
          return if name.size > ELEMENT_SPAN
          if value = given_last(bytes, {dot - NAMED_BEFORE, 0}.max, dot, name)
            made = JsScan.made_or_found.match(twin.text_at(value, ELEMENT_SPAN)).try(&.[1])
          end
          element_kind(made || (name if named))
        end

        ELEMENT_SPAN = 100
        class_getter looked_up : Regex { Utf8.tolerant(/\(\s*["'`]([^"'`()]{1,80})["'`]\s*\)(?:\s*\[\s*0\s*\])?\z/) }
        class_getter made_or_found : Regex { Utf8.tolerant(/\A[\s\w$.]*\(\s*["'`]([^"'`()]{1,80})["'`]\s*\)/) }
        class_getter frame_named : Regex { /(?:\A|[^a-z]|i)(?:frame|ifr|ifrm|embed)(?![a-z])|[a-z]I?Fr(?:ame)?(?![a-z])/i }
        class_getter script_named : Regex { /(?:\A|[^a-z])script(?![a-z])|[a-z]Script(?![a-z])/ }

        private def self.element_kind(name : String?) : String?
          return unless name
          return SCRIPT_SRC if JsScan.script_named.matches?(name)
          FRAME_SRC if JsScan.frame_named.matches?(name)
        end

        # `a.href=next;return a.hostname`: a link that is only there to take a URL apart.
        private def self.taken_apart_later?(bytes : Bytes, dot : Int32, to : Int32) : Bool
          stop = skip_space_back(bytes, dot, 0)
          start = word_start(bytes, stop, 0)
          return false if start == stop
          each_word(bytes[0, {to + PARSED_SPAN, bytes.size}.min], bytes[start, stop - start], to) do |_, e|
            return true if member_name(bytes, e).in?(URL_PARTS)
          end
          false
        end

        PARSED_SPAN = 600
        URL_PARTS   = {"host", "hostname", "pathname", "protocol", "search", "hash", "port", "origin"}.map(&.to_slice)

        # Is what `.append(` or its like at `from` is called on a set of jQuery's: `$("#list").append(q)`, `$list.append(q)`?
        # The DOM's own `append` takes a text for a text, and a `FormData` or a list has one as well.
        private def self.jquery_set?(bytes : Bytes, from : Int32, to : Int32) : Bool
          open = skip_space_back(bytes, to, from) - 1
          start = word_start(bytes, skip_space_back(bytes, open, 0), 0)
          return false unless start > 0 && bytes[start - 1] == '.'.ord
          return true if jquery?(bytes, start - 1)
          stop = skip_space_back(bytes, start - 1, 0)
          first = word_start(bytes, stop, 0)
          stop - first > 1 && bytes[first] == '$'.ord
        end

        INSERT_HTML = "execCommand(insertHTML)"

        # A value of the request that the server wrote into the script as a string: `var q="<what ?q= said>"`.
        ASKED    = "request parameter"
        ANSWERED = "request parameter value"

        MAX_ANSWERED = 16

        # Where `kept` has one of `values` as a whole string, as spans of `code`.
        def self.answered_spans(code : String, kept : String, values : Array(String)) : Array({Int32, Int32})
          bytes = kept.to_slice
          found = [] of {Int32, Int32}
          values.each do |value|
            i = 0
            while (at = AsciiBytes.index(bytes, value.to_slice, i)) && found.size < MAX_ANSWERED
              i = at + value.bytesize
              found << {at - 1, i + 1} if at > 0 && i < bytes.size && bytes[at - 1] == bytes[i] && bytes[i].unsafe_chr.in?('"', '\'', '`')
            end
          end
          return found if found.empty? || code.bytesize == kept.bytesize
          twin = Twin.new(kept.to_slice, code.to_slice)
          found.uniq!.sort!.map { |(b, e)| {twin.kept_at(b), twin.kept_at(e)} }
        end

        # Is `$` jQuery in this script, and not a name that a minifier gave to something else?
        class_getter dollar_used : Regex { Utf8.tolerant(/(?<![\w$.])\$(?:\s*+\((?:document|window|this|function)\b|\.(?:fn|ajax)\b)|jQuery/) }

        class_getter dollar_made : Regex { Utf8.tolerant(/\bfunction\s*\*?\s*\$\s*\(/) }

        # Is the source at `b` what the value at `to` begins with, for a sink where nothing else does harm? An address
        # has its scheme there, and jQuery takes a text for markup that opens with a `<`: `$(decodeURIComponent(
        # location.hash.slice(1)))`, not `$("#"+id)`.
        private def self.heads?(bytes : Bytes, sink : String, label : String, to : Int32, b : Int32) : Bool
          return true unless heads_only?(sink)
          return false if sink == LINK && WHOLE_LINK.includes?(label)
          fronts?(bytes, to, b) || (label.ends_with?(TAKEN) && !sink.in?(LINK, JQUERY_CALL))
        end

        private def self.heads_only?(sink : String) : Bool
          sink.in?(LINK, SCRIPT_SRC, FRAME_SRC, IMPORT, JQUERY_CALL)
        end

        # What may stand in front of it: names, brackets and the signs that let one of two through.
        FRONT = ".(?:|&!".to_slice

        private def self.fronts?(bytes : Bytes, to : Int32, b : Int32) : Bool
          (to...b).all? { |i| FRONT.includes?(bytes[i]) || ident_char?(bytes[i].unsafe_chr) || bytes[i].unsafe_chr.ascii_whitespace? }
        end

        # The code near a source, as the text of it and where that begins. A sink further away has none in its statement.
        private record Near, text : String, at : Int32

        # How much longer than its statement's window the text around a source is, for the sink itself.
        SINK_SPAN = 200

        private def self.near(code : String, sources : SourceIndex) : Array(Near)
          bytes = code.to_slice
          reach = WINDOW + SINK_SPAN
          spans = sources.flat_map { |(found, _)| found.map { |(b, e)| {b - reach, e + reach} } }.sort!
          merged = [] of {Int32, Int32}
          spans.each do |(from, to)|
            last = merged.last?
            if last && from <= last[1]
              merged[-1] = {last[0], {last[1], to}.max}
            else
              merged << {from, to}
            end
          end
          return [Near.new(code, 0)] if merged.sum { |(from, to)| to - from } >= bytes.size
          merged.map do |(from, to)|
            from, to = char_start(bytes, {from, 0}.max), char_start(bytes, {to, bytes.size}.min)
            Near.new(Utf8.text(bytes[from, to - from]), from)
          end
        end

        # `i`, or where the next character starts when that is inside of one.
        private def self.char_start(bytes : Bytes, i : Int32) : Int32
          while i < bytes.size && bytes[i] & 0xC0 == 0x80
            i += 1
          end
          i
        end

        # Yields where each match of `re` near a source starts and ends, and its text.
        private def self.each_sink(near : Array(Near), re : Regex, & : Int32, Int32, String ->) : Nil
          near.each do |part|
            part.text.scan(re) { |m| yield part.at + m.byte_begin(0), part.at + m.byte_end(0), m[0] }
          end
        end
      end
    end
  end
end
