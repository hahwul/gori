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
        JQUERY_HTML = "jQuery.html()"

        # Those that only a link's own value counts for. What a renderer walks through is called `e.data` as well
        # (`h("a",{href:e.data.uri})`), and the way back to a list is kept in the storage.
        LINKED_ONLY = {LINK, JQUERY_CALL, JQUERY_ADD}
        NOT_LINKED  = {MESSAGE_DATA, "document.cookie", "web storage", "history.state"}

        # The label of the sink matched at [from, to), or nil when it is none after all.
        private def self.named_sink(live : LiveSources, bytes : Bytes, twin : Twin?, label : String, from : Int32, to : Int32, text : String) : String?
          case label
          when JQUERY_INSERT then twin.try { |both| jquery_insert(bytes, both, label, from, to, text) }
          when ATTRIBUTE     then twin.try { |both| attribute_sink(bytes, both, from, to) }
          when PROPERTY      then twin.try { |both| property_sink(bytes, both, from, to, text) }
          else                    label if real_sink?(live, bytes, twin, label, from, to, text)
          end
        end

        # Is the sink matched at [from, to) what its pattern takes it for?
        private def self.real_sink?(live : LiveSources, bytes : Bytes, twin : Twin?, label : String, from : Int32, to : Int32, text : String) : Bool
          case label
          when NAV_ASSIGN  then !own_location?(bytes, from, text)
          when INSERT_HTML then twin.try(&.text_at(from, to - from).includes?("insertHTML")) || false
          when JQUERY_CALL then jquery_call?(live, text)
          when JQUERY_HTML then sole_argument?(bytes, from, to)
          when LINK        then twin.try { |both| rendered?(both, from) } || false
          else                  true
          end
        end

        # jQuery's `.html(x)` takes one argument: `editor.clean.html(x,tags,attributes)` is a cleaner. A `,` behind the
        # last one is a formatter's, and `$("#a")` takes no notice of more.
        private def self.sole_argument?(bytes : Bytes, from : Int32, to : Int32) : Bool
          stop = statement_bounds(bytes, from, to)[1]
          hi = value_end(bytes, to, stop, false)
          return true if hi == stop || bytes[hi] != ','.ord
          bytes[skip_space(bytes, hi + 1, bytes.size)]? === ')' || jquery?(bytes, from)
        end

        private def self.jquery_call?(live : LiveSources, text : String) : Bool
          text.starts_with?("jQuery") || live.dollar?
        end

        private def self.jquery_insert(bytes : Bytes, twin : Twin, label : String, from : Int32, to : Int32, text : String) : String?
          markup = !text.starts_with?('.') || text.starts_with?(".replaceWith")
          return label if markup && JsScan.markup_literal.matches?(twin.text_at(to, MARKUP_WINDOW))
          JQUERY_ADD if jquery_set?(bytes, from, to)
        end

        # Is the `href:` at `from` one of a link that a render function makes: `h("a",{class:"b",href:q})`, `attrs:{href:q}`?
        # An event for the statistics has one too (`gtag("event","click",{href:q})`).
        private def self.rendered?(twin : Twin, from : Int32) : Bool
          lo = {from - RENDER_SPAN, 0}.max
          JsScan.render_call.matches?(twin.text_at(lo, twin.kept_at(from) - twin.kept_at(lo)))
        end

        RENDER_SPAN = 200
        class_getter render_call : Regex do
          Utf8.tolerant(/(?:["'`](?:a|<a ?\/?>)["'`]\s*,|(?<![\w$])(?:h|_c|createElement|jsx(?:s|DEV)?)\)?\(\s*[\w$.]{1,60}\s*,|(?<![\w$])(?:attrs|props|domProps)\s*:)\s*(?:[\w$.]{1,30}\(\s*)?\{[^{}]*+\z/)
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
          when .starts_with?(".formAction")
            LINK unless state?(bytes, from)
          when .starts_with?(".href")
            LINK unless word_before?(bytes, 0, from, LOCATION) || state?(bytes, from) || taken_apart_later?(bytes, from, to)
          else
            LINK if form?(bytes, twin, from)
          end
        end

        LOCATION = "location".to_slice

        # Is what has its member set at `dot` an object of the script's own: `state.href=q`, `this.href=q`?
        class_getter state_named : Regex { /(?:\A|\.)(?:this|self|state|data|params?|props|opts|options|config|payload|event|item|o)\z/i }

        private def self.state?(bytes : Bytes, dot : Int32) : Bool
          JsScan.state_named.matches?(receiver(bytes, dot))
        end

        # The name in front of the `.` at `dot`, "" for what a call gives.
        private def self.receiver(bytes : Bytes, dot : Int32) : String
          stop = skip_space_back(bytes, dot, 0)
          start = path_start(bytes, stop, 0)
          stop - start > ELEMENT_SPAN ? "" : Utf8.text(bytes[start, stop - start])
        end

        # Is it a form that has its `.action` set at `dot`? A store, a request and an event have one as well.
        class_getter form_named : Regex { /(?:(?<![a-zA-Z])(?i:fo?rm)|(?<=[a-z])Fo?rm)|\Adocument\.(?!body\b)\w+\z/ }

        private def self.form?(bytes : Bytes, twin : Twin, dot : Int32) : Bool
          name = receiver(bytes, dot)
          return element_named(bytes, twin, dot, name).try { |made| JsScan.form_named.matches?(made) } || false if name.empty?
          return true if JsScan.form_named.matches?(name)
          !state?(bytes, dot) && (element_named(bytes, twin, dot, name).try { |made| JsScan.form_named.matches?(made) } || false)
        end

        # What the element in front of the `.` at `dot` was looked up with or made as.
        private def self.element_named(bytes : Bytes, twin : Twin, dot : Int32, name : String) : String?
          if name.empty? # `document.getElementById("preview-frame").src`, `document.forms[0].action`
            from = {dot - ELEMENT_SPAN, 0}.max
            before = twin.text_at(from, twin.kept_at(dot) - twin.kept_at(from)).rstrip
            return "form" if JsScan.forms.matches?(before)
            return JsScan.looked_up.match(before).try(&.[1])
          end
          value = given_last(bytes, {dot - NAMED_BEFORE, 0}.max, dot, name) || return
          JsScan.made_or_found.match(twin.text_at(value, ELEMENT_SPAN)).try(&.[1])
        end

        class_getter forms : Regex { Utf8.tolerant(/\bforms\s*\[[^\[\]]{1,40}\]\z/) }

        # Is the element whose member begins at `dot` a script or a frame, by what it was made as or looked up with, or
        # else by its name?
        private def self.loader(bytes : Bytes, twin : Twin, dot : Int32, *, named = true) : String?
          name = receiver(bytes, dot)
          element_kind(element_named(bytes, twin, dot, name) || (name if named))
        end

        ELEMENT_SPAN = 100
        class_getter looked_up : Regex { Utf8.tolerant(/\(\s*["'`]([^"'`()]{1,80})["'`]\s*\)(?:\s*\[\s*0\s*\])?\z/) }
        class_getter made_or_found : Regex { Utf8.tolerant(/\A[\s\w$.]*\(\s*["'`]([^"'`()]{1,80})["'`]\s*\)/) }
        # Not a `keyframe`, nor the frame that a picture stands in (`imgFrame`).
        class_getter frame_named : Regex { /(?i:iframe|(?:\A|[^a-z])(?:ifrm?|embed)(?![a-z]))|(?:\A|[_\-.])frame\z|(?<!key|time|img|image|photo|picture|[a-z]Img)Frame\z/ }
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
          # `$("#list").get(0)` is an element.
          behind = skip_space_back(bytes, start - 1, 0)
          return false if behind > 0 && bytes[behind - 1] == ')'.ord && open_of(bytes, behind - 1, {behind - WINDOW, 0}.max).try { |at| word_before?(bytes, 0, at, GET) }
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

        # Where `kept` has one of `values` as a whole string, as spans of `code`, in which the inside of it is blank:
        # `'<a href="/x">'` holds no string "/x".
        def self.answered_spans(code : String, kept : String, values : Array(String)) : Array({Int32, Int32})
          found = quoted_spans(code, kept, values)
          found.select! { |(b, e)| code.byte_slice(b, 1).in?("\"", "'", "`") && (b + 1...e - 1).all? { |i| code.to_slice[i] == ' '.ord } }
          found.uniq!.sort!
        end

        private def self.quoted_spans(code : String, kept : String, values : Array(String)) : Array({Int32, Int32})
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
          found.sort!.map { |(b, e)| {twin.kept_at(b), twin.kept_at(e)} }
        end

        # Is `$` jQuery in this script, and not a name that a minifier gave to something else?
        class_getter dollar_used : Regex { Utf8.tolerant(/(?<![\w$.])\$(?:\s*+\((?:document|window|this|function)\b|\.(?:fn|ajax)\b)|jQuery/) }

        class_getter dollar_made : Regex { Utf8.tolerant(/\bfunction\s*\*?\s*\$\s*\(/) }

        # Is the source at [b, e) what the value at `to` begins with, for a sink where nothing else does harm? An address
        # has its scheme there, and jQuery takes a text for markup that opens with a `<`: `$(decodeURIComponent(
        # location.hash.slice(1)))`, not `$("#"+id)`.
        private def self.heads?(bytes : Bytes, twin : Twin?, sink : String, label : String, to : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          return true unless heads_only?(sink)
          taken = label.ends_with?(TAKEN)
          jquery = sink.in?(JQUERY_CALL, JQUERY_ADD)
          front = front(bytes, to, b, taken, jquery)
          return false if front.no?
          return true if taken
          return !WHOLE_LINK.includes?(label) || JsScan.asked_of.matches?(Utf8.text(bytes[e, {hi - e, MARKUP_WINDOW}.min])) if front.reader?
          # A browser escapes the path, and the app has a page at each of its folders.
          return false if word_before?(bytes, b, e, PATHNAME) && !(jquery && JsScan.decodes_again.matches?(Utf8.text(bytes[to...b])))
          starts_anew?(bytes, twin, jquery, label, e, hi)
        end

        private def self.heads_only?(sink : String) : Bool
          sink.in?(LINK, SCRIPT_SRC, FRAME_SRC, IMPORT, JQUERY_CALL, JQUERY_ADD)
        end

        # Is the rest of a `location.hash`, a `location.search` or a whole URL that is read behind `e` without its first
        # sign? What begins with a `#` or a `?` leads nowhere else, and jQuery looks an element up by it.
        private def self.starts_anew?(bytes : Bytes, twin : Twin?, jquery : Bool, label : String, e : Int32, hi : Int32) : Bool
          whole = WHOLE_LINK.includes?(label)
          return true unless whole || SIGNED.includes?(label)
          return true if whole && !jquery && part_taken?(bytes, skip_space(bytes, e, hi), hi)
          return false unless twin
          behind = twin.text_at(whole ? e : sign_kept(bytes, twin, e, hi), SIGN_WINDOW)
          JsScan.sign_cut.matches?(behind) && !(whole && JsScan.hash_of.matches?(behind))
        end

        # `location.href.substring(location.href.indexOf("#"))` is its hash, and so is `.match(/#.*/)`.
        class_getter hash_of : Regex { Utf8.tolerant(%r{\A\s*\.(?:(?:substring|substr|slice)\s*\(\s*[\w$.]{1,60}\.(?:lastI|i)ndexOf\s*\(\s*(["'`])#\1\s*\)\s*\)|match\s*\(\s*/#[^()\n/]{0,40}/\s*\))}) }

        SIGN_WINDOW = 160
        class_getter sign_cut : Regex do
          Utf8.tolerant(%r{\A[\s)]*+(?:\[\s*[1-9]|\.(?:slice|substr|substring)\s*\(\s*(?!0\s*[,)]|-)|\.split\s*\([^()\n]{1,60}\)\s*(?:\[\s*[1-9]|\.(?:pop|slice)\s*\()|\.match\s*\([^\n]{1,100}?\)\s*\[\s*[1-9]|\.replace(?:All)?\s*\(\s*(?:(["'`])[#?][^"'`]*\1|/(?:\^?\\?[#?][\w=!\-]*|\^?\[[^\]^/]*[#?][^\]/]*\][+*]?|\^?\.\*[^/\n]{0,40})/[a-z]*)\s*,\s*(["'`])\2)})
        end

        private enum Front
          No
          Yes
          Reader
        end

        # What may stand in front of it: names, brackets and the signs that let one of two through. A `(` only behind
        # what gives the text on or reads a parameter of it: `paths.product(id)` puts one into a path.
        FRONT  = ".(?:|&!".to_slice
        PASSES = {"decodeURIComponent", "decodeURI", "unescape", "String", "atob"}.map(&.to_slice)
        class_getter cleaner : Regex { /saniti[sz]e|clean|strip|without|remove|escape/i }
        # What follows a whole URL that a call reads one parameter of: `getParam(location.href,"next")`,
        # `new URL(location.href).searchParams`. It gives the URL back otherwise.
        class_getter asked_of : Regex { /\A\s*(?:,|\)\s*\??[.\[])/ }
        class_getter parameter_reader : Regex { /\A(?:URLSearchParams|URL|qs)\z|param|quer/i }

        private def self.front(bytes : Bytes, to : Int32, b : Int32, taken : Bool, jquery : Bool) : Front
          front = Front::Yes
          (to...b).each do |i|
            next if ident_char?(bytes[i].unsafe_chr) || bytes[i].unsafe_chr.ascii_whitespace?
            return Front::No unless FRONT.includes?(bytes[i])
            next unless bytes[i] == '('.ord
            stop = skip_space_back(bytes, i, to)
            name = bytes[word_start(bytes, stop, to)...stop]
            next if name.empty? || PASSES.includes?(name)
            return Front::No if taken || !reads_parameter?(Utf8.text(name), jquery)
            front = Front::Reader
          end
          front
        end

        private def self.reads_parameter?(name : String, jquery : Bool) : Bool
          return false if JsScan.url_editor.matches?(name) || JsScan.cleaner.matches?(name)
          JsScan.parameter_reader.matches?(name) || (!jquery && JsScan.value_getter.matches?(name))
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
