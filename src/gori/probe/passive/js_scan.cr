require "../../ascii_bytes"
require "../../utf8"
require "./js_flow"
require "./js_names"
require "./markup"
require "./text_sieve"

module Gori
  module Probe
    module Passive
      # Lightweight, structure-aware JavaScript scanning shared by the client-side rules
      # (DOM XSS, DOM clobbering, prototype pollution, postMessage). There is no JS parser in
      # the tree and a per-flow passive scan can't afford one, so this is deliberately a
      # heuristic — NOT a real AST taint analysis. Two services:
      #
      #   * `scripts` extracts the executable JS out of a response: each inline <script> body
      #     from an HTML page, or the whole body of a JS response. Externals (`src=`) and
      #     non-JS <script type> blocks (json/template/importmap) are skipped.
      #   * `strip` blanks out comments and string/template literals, replacing their CONTENTS
      #     with spaces (offsets preserved). What remains is *code*: a sink/source keyword that
      #     lived inside a string or comment ("use innerHTML safely", // TODO location.hash)
      #     can no longer produce a false match, and a rule can still measure source<->sink
      #     proximity on the cleaned text because character indices line up with the original.
      #
      # DOM XSS runs over the STRIPPED code (Context#client_code) so string/comment noise is
      # gone; the string-literal-driven rules (postMessage "message"/"*", prototype-pollution
      # "__proto__" keys) run over the RAW fragments (Context#client_scripts).
      module JsScan
        # Inline <script>…</script>; group 1 = attributes, group 2 = body. `[\s\S]` matches
        # across newlines without depending on the DOTALL flag; non-greedy stops at the first
        # closing tag.
        class_getter script_block : Regex { Utf8.tolerant(/<script\b([^>]*+)>((?:[^<]++|<(?!\/script\s*>))*+)<\/script\s*>/i) }
        # A src= attribute (external script — its inline body is empty) or a non-executable
        # <script type> (data/template island, not JS).
        class_getter has_src : Regex { /(?<![\w-])src\s*=/i }
        class_getter non_js_type : Regex { /\btype\s*+=\s*+["']?\s*+(?:application\/(?:[\w.\-]+\+)?json|text\/(?:template|html|markdown|ng-template|x-(?!javascript|ecmascript)[\w.\-]+)|x-shader\/|importmap|speculationrules)/i }

        # Character window (each side) used to bound a DOM-XSS source<->sink correlation to the
        # same statement. Large enough for a real one-liner, small enough to stay cheap and to
        # not bridge unrelated minified statements.
        WINDOW = 250

        # The label of an `e.data` source, which only a script with a message listener makes tainted.
        MESSAGE_DATA = "postMessage data"

        # DOM taint sources. Case-sensitive (JS identifiers are), each a fixed label used only
        # for a safe evidence string (never the tainted value itself).
        # The order of this list is SEMANTIC, not cosmetic: `source_reaching` walks it and
        # returns the FIRST entry with an occurrence in the window, so it is the priority with
        # which a statement carrying several sources is labelled. `source_spans` fills these
        # buckets with fewer scans than there are entries (see SOURCE_SCANS) but keeps this
        # order, so the label a window reports is unchanged.
        class_getter sources : Array({Regex, String}) do
          ([
            {/\blocation\??\.hash\b/, "location.hash"},
            {/\blocation\??\.search\b/, "location.search"},
            {/\blocation\??\.(?:href|pathname)\b/, "location.href"},
            {/\bdocument\.URL\b/, "document.URL"},
            {/\bdocument\.documentURI\b/, "document.documentURI"},
            {/\bdocument\.baseURI\b/, "document.baseURI"},
            {/\bdocument\.referrer\b/, "document.referrer"},
            {/\bdocument\.cookie\b/, "document.cookie"},
            {/\bdocument\.location\b/, "document.location"},
            {/\bwindow\.name\b/, "window.name"},
            {/\bhistory\.state\b/, "history.state"},
            {/\b(?:#{MESSAGE_VARS.join('|')})\.data\b/, MESSAGE_DATA},
            {/\b(?:localStorage|sessionStorage)\.getItem\b/, "web storage"},
            # No `URLSearchParams` entry, deliberately. It was here and it is DOMINATED: the
            # source↔sink window is bounded by BOUNDS (';' '{' '}' '\n'), so a constructor in an
            # earlier statement was never reachable, and every in-statement TAINTED construction
            # already carries its own listed source — `new URLSearchParams(location.search)`,
            # `(window.location.search)`, `(location.hash.slice(1))` all match location.search /
            # location.hash right beside it. There is no one-liner where the bare identifier is the
            # only source token AND the flow is tainted, so it contributed zero unique findings.
            # What it did contribute is a false pair on ordinary SPA code:
            # `location.href = "/x?" + new URLSearchParams(form)` — untainted input, benign
            # navigation — reported as DOM-XSS against the `location assignment` sink below.
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # How `source_spans` actually walks the script. Nine of the SOURCES entries above share a
        # literal prefix — `location.` (3) and `document.` (6) — and scanning them one pattern at
        # a time re-walked the whole script once per entry for a prefix PCRE could have matched
        # once. Each tuple is {regex with ONE capture group, index of the SOURCES entry each
        # captured alternative belongs to}; an entry not named here is scanned on its own.
        #
        # This is NOT the "one big alternation" that was tried and rejected before (14 dissimilar
        # patterns unioned measured SLOWER than 14 separate scans, 1.40ms vs 0.96ms). The
        # difference is the shared LITERAL PREFIX: `\bdocument\.` still gives PCRE2 the anchor it
        # skips on, so the 6-way factored scan costs what ONE of the six cost (67.5µs vs 6×67µs),
        # while a union of patterns with nothing in common has no anchor left to use. Factor by a
        # common prefix; do not union by convenience. Measured over the 256 KiB bundle fixture:
        # the whole index build went 1009µs → 533µs.
        #
        # The captured alternative decides which SOURCES bucket a span lands in, so the resulting
        # index is IDENTICAL to the one 14 separate scans produced — same buckets, same order,
        # same spans — and `source_reaching`'s priority semantics are untouched.
        class_getter source_scans : Array({Regex, Hash(String, Int32)}) do
          ([
            {/\blocation\??\.(hash|search|href|pathname)\b/, {"hash" => 0, "search" => 1, "href" => 2, "pathname" => 2}},
            # `document.location.host` and its like are the page's own, not the attacker's.
            {/\bdocument\.(URL|documentURI|baseURI|referrer|cookie|location(?!\s*\.\s*(?:protocol|host|hostname|origin|port)\b))\b/,
             {"URL" => 3, "documentURI" => 4, "baseURI" => 5, "referrer" => 6, "cookie" => 7, "location" => LOCATION_SLOT}},
            # `new URL(window.location).searchParams.get("next")`
            {/\bURL\s*\(\s*(?:window\s*\.\s*)?\K(location)(?=\s*\))/, {"location" => LOCATION_SLOT}},
          ] of {Regex, Hash(String, Int32)}).map { |(re, slots)| {Utf8.tolerant(re), slots} }
        end

        LOCATION_SLOT = 8

        # The names a message handler's event goes by.
        MESSAGE_VARS = %w[e ev evt event msg message originalEvent]

        # Where the `MESSAGE_DATA` source matches. Its short names leave PCRE no literal to
        # skip to, so it was two thirds of the source index (7µs of 10µs over an 11 KB script);
        # opening on `.data` and looking back for a name costs 0.4µs. One
        # lookbehind branch per name: PCRE2 before 10.43 wants each of a fixed length.
        class_getter message_data_scan : Regex { Utf8.tolerant(/\.data\b(?<=#{MESSAGE_VARS.join('|') { |name| "\\b#{name}\\.data" }})/) }

        # A message handler written in place, up to its body, over STRIPPED code: `"message"` is seven
        # blanks there. Another event of seven letters has no `data`. The groups are its parameter.
        # Two patterns, each with a literal PCRE skips ahead on.
        class_getter message_handlers : Array({Regex, Regex?}) do
          function = /[\s(]*+(?:async\b\s*+)?(?:function\b[^(]{0,80}\(\s*+([\w$]++)[^)]{0,500}\)|([\w$]++)\s*+(?:\)\s*+)?=>)/
          [{Utf8.tolerant(/addEventListener\s*(?:\?\.\s*)?\(\s*["'`] {7}["'`]\s*,#{function}/), nil}, {Utf8.tolerant(/onmessage\s*=(?!=)#{function}/), on_message},
           {Utf8.tolerant(/attachEvent\s*\(\s*["'`] {9}["'`]\s*,#{function}/), old_event}, {Utf8.tolerant(/\bmessageEvent\s*,#{function}/), old_event}]
        end

        # Prefilters for the rarer ways to register a listener, a third of the time of the pattern each:
        # the words themselves open on letters that every script is full of.
        class_getter on_message : Regex { Utf8.tolerant(/message(?<=onmessage)\s*=(?!=)/) }
        class_getter old_event : Regex { Utf8.tolerant(/Event\b(?<=attachEvent|\bmessageEvent)/) }

        class_getter data_member : Regex { Utf8.tolerant(/\.data\b/) }

        # Two more that PCRE finds faster from their end, each with where its first name starts: a third of
        # the time for the same spans.
        class_getter from_the_end : Hash(String, Regex) do
          {"history.state" => Utf8.tolerant(/y\.state\b(?<=\bhistory\.state)/),
           "web storage"   => Utf8.tolerant(/Storage\.getItem\b(?<=\blocalStorage\.getItem|\bsessionStorage\.getItem)/)}
        end

        # SOURCES entries no SOURCE_SCANS group covers, scanned individually. DERIVED, not
        # written out: a hardcoded index list is a silent-failure shape here, because a new
        # SOURCES entry that nobody remembers to add would leave its bucket permanently empty —
        # that taint source simply stops producing pairs, with no compile error and no spec
        # failure (a per-label spec enumerates the labels that exist, so it stays green too).
        # Deriving it means the union always covers SOURCES by construction.
        class_getter solo_sources : Array(Int32) { (0...JsScan.sources.size).reject { |i| JsScan.source_scans.any? { |(_, slots)| slots.each_value.includes?(i) } } }

        # The navigation sinks' labels. A source reaches these only where it can choose the URL's
        # scheme or host; see `steers?`.
        NAV_ASSIGN = "location assignment"
        NAV_CALL   = "location.replace/assign"
        NAV_OPEN   = "window.open"
        TIMER      = "setTimeout/setInterval"

        JQUERY_INSERT = "jQuery insertion"
        class_getter markup_literal : Regex { Utf8.tolerant(/\A\s*["'`]\s*<[a-z!]/i) }
        MARKUP_WINDOW = 40

        # HTML/JS execution sinks. Each keys on a distinctive identifier so PCRE's first-byte
        # optimisation skips clean code fast (like body_leaks' per-pattern loop). Sinks whose
        # payload is normally a string (setTimeout/eval) still work post-strip: a `foo+source`
        # concatenation leaves `source` as code even after the string half is blanked.
        class_getter sinks : Array({Regex, String}) do
          ([
            {/\.(?:inner|outer)HTML\s*\+?=(?!=)/, "innerHTML"},
            {/\.insertAdjacentHTML\s*\(/, "insertAdjacentHTML"},
            {/\bdocument\.write(?:ln)?\s*\(/, "document.write"},
            {/\.srcdoc\s*=(?!=)/, SRCDOC},
            {/\beval(?:\s*\)|\s*\?\.)?\s*\(/, "eval"}, # and `(0,eval)(…)`
            {/(?<![\w$.])Function\s*\(/, "Function"},  # with `new` or without
            {/\.globalEval\s*\(/, "jQuery.globalEval"},
            {/\.bypassSecurityTrust(?:Html|Script)\s*\(/, "bypassSecurityTrustHtml"},
            {/\bset(?:Timeout|Interval)\s*\(/, TIMER},
            # With the prop's own `:{__html:` / `={{__html:`: a `{` ends a statement here, so without
            # it the value React code writes was outside the window.
            {/\bdangerouslySetInnerHTML\b(?:\s*[:=]\s*\{{1,2}\s*__html\s*:)?/, "dangerouslySetInnerHTML"},
            # `(?!\))` keeps the ARGUMENT-LESS form out: `$(el).html()` READS the markup, it does not
            # write it — the same distinction the `(?!=)` guards above draw between `=` and `==`.
            # `\s*` before it so a newline-wrapped argument still counts as a sink.
            {/\.html\s*\(\s*(?!\))/, JQUERY_HTML},
            # Navigation sinks. A tainted navigation target is how `javascript:`-URL XSS and
            # client-side open redirect both land, and neither is reachable through the HTML/eval
            # sinks above. The bare-`location` form deliberately also matches `document.location =`
            # and `window.location =` (the `\b` holds after the dot); `(?!=)` keeps `==`/`===` out.
            {/\blocation(?:\.href)?\s*=(?!=)/, NAV_ASSIGN},
            {/\blocation\.(?:replace|assign)\s*\(/, NAV_CALL},
            {/\bwindow\.open\s*\(/, NAV_OPEN},
            # HTML-parsing sinks: both turn a string into live nodes, which is the same capability
            # as innerHTML once the result is inserted.
            {/\.createContextualFragment\s*\(/, "createContextualFragment"},
            {/\.setHTMLUnsafe\s*\(/, "setHTMLUnsafe"},
            {/\bparseFromString\s*\(/, "DOMParser.parseFromString"},
            # jQuery parses a string of markup; `FormData.append("k",v)` and the DOM's own do not. Opens
            # on `pend(`, a literal PCRE skips ahead on: 12µs a bundle, not 150µs.
            {/pend\s*\((?=\s*["'`\w$(])(?<=\.append\(|\.prepend\()/, JQUERY_INSERT},
            {/\.(?:replaceWith|after|before)\s*\((?=\s*["'`\w$(])/, JQUERY_INSERT},
            # The property as a render function gives it, `h("div",{innerHTML:q})`.
            {/\binnerHTML(?<=[{,\s]innerHTML)\s*:/, "innerHTML"},
            {/\bhref(?<=[{,\s]href)\s*:/, LINK},
            # What these do is told by the name of the attribute, or by the element (`named_sink`).
            {/\.(?:setAttribute(?:NS\s*\([^,()]{1,60},|\s*\()|(?:attr|prop)\s*\()\s*["'`] +["'`]\s*,/, ATTRIBUTE},
            {/\.(?:href|action|formAction|src|text|textContent|innerText)\s*=(?!=)/, PROPERTY},
            {/(?<![\w$.])import\s*\(/, IMPORT},
            {/(?<![\w$.])(?:\$|jQuery)\s*\(/, JQUERY_CALL},
            {/\.parseHTML\s*\(/, "jQuery.parseHTML"},
            {/\bparseHTMLUnsafe\s*\(/, "parseHTMLUnsafe"},
            {/\.execCommand\s*\(\s*["'`] {10}["'`]\s*,[^,()]{0,40},/, INSERT_HTML},
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # A random-access `Char` view over a script's bytes, so the lexer below reads in place.
        # `String#chars` built an `Array(Char)` instead, ~1 MiB for a 256 KiB bundle, on the fiber
        # the passive scan shares with the proxy.
        #
        # Every token the lexer looks for is ASCII, and no byte of a multi-byte UTF-8 character
        # is, so a script with non-ASCII text lexes the same by byte as by character. This is a
        # struct wrapping a borrowed slice, so it allocates nothing.
        private struct ByteChars
          def initialize(@bytes : Bytes)
          end

          def [](index : Int32) : Char
            @bytes[index].unsafe_chr
          end

          # The first byte at or after `from` that can start a comment, a string or a regex
          # (`/ " ' ``), or the end.
          def token_at(from : Int32) : Int32
            AsciiBytes.index_any(@bytes, from, 0x2F_u8, 0x22_u8, 0x27_u8, 0x60_u8)
          end

          # The first byte at or after `from` that a string opened by `quote` cannot treat as plain
          # content: an escape, the closing delimiter, a template's `$` or the newline that ends any
          # other. The end if none.
          def string_stop(from : Int32, quote : Char) : Int32
            close = quote.ord.to_u8
            AsciiBytes.index_any(@bytes, from, close, 0x5C_u8, quote == '`' ? 0x24_u8 : 0x0A_u8, close)
          end

          # The index of the last non-space byte in [from, to), or nil.
          def last_code(from : Int32, to : Int32) : Int32?
            i = to
            while i > from
              i -= 1
              return i unless @bytes[i].unsafe_chr.ascii_whitespace?
            end
            nil
          end

          # The first `byte` at or after `from`, or the end.
          def seek(byte : UInt8, from : Int32) : Int32
            from < @bytes.size ? (@bytes.index(byte, from) || @bytes.size) : @bytes.size
          end
        end

        # Executable JS fragments in a response body, RAW (not yet stripped). `html`/`js` come
        # from the Context content-type gates.
        def self.scripts(text : String?, html : Bool, js : Bool) : Array(String)
          return [] of String if text.nil? || text.empty?
          return [text] if js
          blocks = [] of String
          return blocks unless html
          comments = Comments.new(text.to_slice)
          closed_part(text).scan(JsScan.script_block) do |m|
            next if comments.hide?(m.byte_begin(0), m.byte_end(0))
            inline_code(m).try { |body| blocks << body }
          end
          blocks
        end

        # The `<!-- … -->` around the script elements of a page, asked in document order. A script
        # inside one never runs.
        private class Comments
          # How far back a tag may open and still hold the `<!--` in one of its attributes.
          TAG_WINDOW = 300

          def initialize(@bytes : Bytes)
            @past = 0 # where the last element or comment ended
            @open = nil.as(Int32?)
            @open = open_after(0)
          end

          # Is the element at [from, to) inside a comment? What the element holds opens none.
          def hide?(from : Int32, to : Int32) : Bool
            return true if @past > from
            while (open = @open) && open < from
              stop = close_after(open + 2)
              # One that never closes is a capture cut short, or text that only looks like one.
              break @open = nil if stop.nil?
              @open = open_after(stop)
              next unless stop > from
              @past = stop
              return true
            end
            @past = to
            @open = open_after(to) if @open.try(&.<(to))
            false
          end

          private def open_after(from : Int32) : Int32?
            while open = AsciiBytes.index_ci(@bytes, COMMENT_OPEN, from)
              return open unless in_tag?(open)
              from = open + 4
            end
            nil
          end

          # `<a title="<!--">`
          private def in_tag?(at : Int32) : Bool
            stop = {at - TAG_WINDOW, 0}.max
            i = at
            while (i -= 1) >= stop
              return false if @bytes[i] == '>'.ord
              return @bytes[i + 1].unsafe_chr.ascii_letter? if @bytes[i] == '<'.ord
            end
            false
          end

          # Past the `-->`, or the `--!>` that browsers take for one.
          private def close_after(from : Int32) : Int32?
            while at = AsciiBytes.index_ci(@bytes, DASHES, from)
              return at + 3 if @bytes[at + 2]? == '>'.ord
              return at + 4 if @bytes[at + 2]? == '!'.ord && @bytes[at + 3]? == '>'.ord
              from = at + 1
            end
            nil
          end

          DASHES = "--".to_slice
        end

        # The code of a SCRIPT_BLOCK match, or nil when it holds none.
        private def self.inline_code(m : Regex::MatchData) : String?
          return nil if m[2].empty?
          return nil if JsScan.has_src.matches?(m[1])     # external script; body is decorative
          return nil if JsScan.non_js_type.matches?(m[1]) # data/template island, not code
          m[2]
        end

        # The page up to its last `</script>`. Behind that no block ends, and `script_block` would read to the
        # end of the page from every `<script>` there.
        private def self.closed_part(text : String) : String
          bytes = text.to_slice
          stop = last_close(bytes) || return ""
          AsciiBytes.index_ci(bytes[stop..], SCRIPT_OPEN) ? text.byte_slice(0, stop) : text
        end

        private def self.last_close(bytes : Bytes) : Int32?
          i = bytes.size
          while i = bytes.rindex('<'.ord.to_u8, i - 1)
            if AsciiBytes.starts_with_ci?(bytes[i..], SCRIPT_CLOSE)
              stop = skip_space(bytes, i + SCRIPT_CLOSE.size, bytes.size)
              return stop + 1 if bytes[stop]? === '>'
            end
            break if i == 0
          end
        end

        SCRIPT_OPEN  = "<script".to_slice
        SCRIPT_CLOSE = "</script".to_slice

        # `scripts`, one fragment at a time with the BYTE offset it starts at in `text` (0 for a
        # JS response, which is one fragment). The passive JS reference scan (#1243) records
        # where in the response a literal sat, which `scripts`' bare strings cannot say; the two
        # share this walk so they cannot disagree about which blocks are code.
        def self.each_script(text : String, html : Bool, js : Bool, & : String, Int32 ->) : Nil
          return if text.empty?
          if js
            yield text, 0
          elsif html
            closed_part(text).scan(JsScan.script_block) do |m|
              inline_code(m).try { |body| yield body, m.byte_begin(2) }
            end
          end
        end

        # The two output sides of one lex pass, so the lexers below never spell a nil test.
        # A nil side is one this call is not building (`strip` builds only `code`,
        # `strip_comments` only `kept`); `strip_both` builds both.
        #
        # Each side is a COPY of the source, and the lexer can only blank a byte range of
        # it: `blank` on both sides, `blank_code` on the code side alone. So "every BYTE offset in
        # either view is the source's offset", the invariant this file and `JsRefs` rest on, is
        # the shape rather than an argument, and a code char costs nothing at all. Writing every
        # char into two `String::Builder`s instead was most of the lex on a 1 MiB bundle.
        private struct Sink
          def initialize(@code : Bytes?, @kept : KeptCopy?, @literals : Array(Literal)? = nil)
          end

          def literal(from : Int32, to : Int32, quote : Char) : Nil
            @literals.try(&.<<(Literal.new(from, to, quote)))
          end

          def blank(from : Int32, to : Int32) : Nil
            blank_code(from, to)
            @kept.try(&.blank(from, to))
          end

          def blank_code(from : Int32, to : Int32) : Nil
            @code.try(&.[from, to - from].fill(0x20_u8))
          end
        end

        # The side that keeps the strings: the script itself up to the first comment that has to go. Four
        # scripts in ten have none.
        private class KeptCopy
          getter text : String
          @bytes : Bytes?

          def initialize(@text : String)
          end

          def blank(from : Int32, to : Int32) : Nil
            (@bytes ||= copy)[from, to - from].fill(0x20_u8)
          end

          private def copy : Bytes
            source = @text
            @text = String.new(source.bytesize) do |buf|
              buf.copy_from(source.to_unsafe, source.bytesize)
              {source.bytesize, source.ascii_only? ? source.bytesize : 0}
            end
            Bytes.new(@text.to_unsafe, @text.bytesize)
          end
        end

        # Blank // line comments, /* */ block comments, and '…' / "…" / `…` string literals,
        # replacing their CONTENTS with spaces so byte offsets are preserved. A single
        # conservative left-to-right pass. Regex literals are consumed as one token but kept
        # verbatim (see `lex_regex`): a `"` or `//` inside one must not open a string or a
        # comment. Every consumed byte emits exactly one byte, so indices stay aligned.
        def self.strip(js : String) : String
          return js if js.empty?
          lex(js, code: true, kept: false)[0]
        end

        # Blank ONLY // and /* */ comments, keeping string/template CONTENTS intact (offsets
        # preserved). For the string-literal-keyed rules (postMessage "message"/"*", prototype
        # pollution "__proto__") that need those literals visible but must NOT match keywords
        # inside commented-out example/debug code. Strings are copied verbatim so an embedded
        # `//` or `/*` (e.g. in a URL literal) is not mistaken for a comment.
        def self.strip_comments(js : String) : String
          return js if js.empty?
          lex(js, code: false, kept: true)[1]
        end

        # BOTH projections of one script from ONE pass: `{strip(js), strip_comments(js)}`.
        #
        # The two differ only in what they EMIT for a string literal's contents — they consume
        # the script identically, token for token and index for index (an escape pair, a `${…}`
        # interpolation and a closing quote are found at the same offsets whether the contents
        # are blanked or copied). So a Context that needs both — every HTML or JS flow does, one
        # for the DOM-XSS/clobbering rules and one for the postMessage/prototype-pollution rules
        # — was lexing the same bytes twice. Fusing saves the walk: measured over the 256 KiB
        # bundle in bench/probe_passive_bench, 1.75ms → 1.47ms (before `Sink` stopped copying char
        # by char).
        #
        # Not a third lexer: `lex` below is the only one, and `strip`/`strip_comments` are it
        # with the other side's builder left nil. Keeping one walk is the point — a copy of this
        # control flow that drifted would desync the two views' offsets, which is the exact
        # failure `lex_string` is written the way it is to prevent.
        def self.strip_both(js : String) : {String, String}
          return {js, js} if js.empty?
          lex(js, code: true, kept: true)
        end

        # A string, a template or a regex: its opening delimiter is at `from` and `to` is just behind it.
        # `quote` is that delimiter, a `/` for a regex.
        record Literal, from : Int32, to : Int32, quote : Char

        # `strip_both` and every literal, in the order in which they open.
        def self.literals(js : String) : {String, String, Array(Literal)}
          found = [] of Literal
          return {js, js, found} if js.empty?
          code, kept = lex(js, code: true, kept: true, literals: found)
          {code, kept, found.sort_by!(&.from)}
        end

        # Opens a string / template literal. `ByteChars#token_at` stops on the same three, so a
        # quote added here and not there would never open a string in top-level code.
        private def self.quote?(ch : Char) : Bool
          ch == '\'' || ch == '"' || ch == '`'
        end

        # The single left-to-right lexer behind all three entry points above, building the
        # sides asked for ("" for a side it was not asked for).
        private def self.lex(js : String, *, code : Bool, kept : Bool, literals : Array(Literal)? = nil) : {String, String}
          src = js.to_slice
          kept_side = KeptCopy.new(js) if kept
          code_s = blanked_copy(js, code) do |code_buf|
            lex(ByteChars.new(src), src.size, Sink.new(code_buf, kept_side, literals))
          end
          {code_s, kept_side.try(&.text) || ""}
        end

        # A copy of `js` that the block blanks in place, as the String it becomes (or "" and a nil
        # side when `want` is false). The lexer writes straight into the String's own buffer: a
        # `Bytes` side then `String.new(bytes)` copied every script twice per view, 1 MiB per
        # 256 KiB bundle for the pair (bench/probe_passive_bench, `JS bundle flow`). An ASCII script stays
        # one, for blanking writes only spaces. In another each blanked multi-byte character has become
        # several, and the first scan would count them one at a time.
        private def self.blanked_copy(js : String, want : Bool, & : Bytes? -> Nil) : String
          unless want
            yield nil
            return ""
          end
          String.new(js.bytesize) do |buf|
            buf.copy_from(js.to_unsafe, js.bytesize)
            yield Bytes.new(buf, js.bytesize)
            {js.bytesize, js.ascii_only? ? js.bytesize : Utf8.char_count(Bytes.new(buf, js.bytesize))}
          end
        end

        # A run of plain code at a time: nothing in it can start a token, so it is skipped without
        # a look at each token test, and only the run's last non-space char is worth reading. Going
        # char by char, dispatch and `last` included, was 24µs of the 40µs DomXss took over an
        # 11 KB script (bench/probe_passive_bench).
        private def self.lex(chars : ByteChars, n : Int32, out_to : Sink) : Nil
          i = 0
          last = -1 # index of the last non-space CODE char, for `regex_start?`
          while i < n
            run = i
            i = chars.token_at(i)
            break if i >= n
            last = chars.last_code(run, i) || last
            # The branch order (comment, then string, then regex) is what both projections use.
            if j = lex_comment_at(chars, i, n, out_to)
              i = j
            elsif j = lex_literal_at(chars, i, n, out_to, -1, last)
              i = j
              last = i - 1 # a literal ends an operand: its closing delimiter makes a `/` division
            else
              last = i # a `/` that divides
              i += 1
            end
          end
        end

        # Code chars after which a `/` starts a regex literal rather than a division. A `)` or `]`
        # is not here (`(a)/b`, `x[0]/2`), and neither is an identifier other than REGEX_KEYWORDS:
        # the usual heuristic, but for the `)` of an `if (x) /re/.test(y)`. Nor are `<` and `>`:
        # raw JSX's `</div>` and `<b>/path</b>` are far commoner than `a < /re/`. The `>` of a `=>`
        # is one (`e=>/^https?:\/\//.test(e)`).
        REGEX_AFTER = "(,=:[!&|?{};+-*%~^"

        # Keywords after which a `/` opens a regex (`return/^a/.test(e)`, minified).
        REGEX_KEYWORDS = %w[return typeof case delete void in of new throw yield await else do]

        # Behind the `)` of these comes a statement, not a value that could be divided.
        CONDITION_KEYWORDS = %w[if for while with]
        # How far back the `(` of one is looked for.
        CONDITION_WINDOW = 200
        CONDITION_DEPTH  =   8

        # Can a `/` start a regex here? `last` is the index of the last non-space code char (-1
        # at the start of the fragment).
        private def self.regex_start?(chars : ByteChars, last : Int32) : Bool
          return true if last < 0
          p = chars[last]
          if p == '+' || p == '-'
            # `a++ / b`: a postfix ++/-- ends an operand.
            !(last > 0 && chars[last - 1] == p)
          elsif p == '>'
            last > 0 && chars[last - 1] == '='
          elsif REGEX_AFTER.includes?(p)
            true
          elsif ident_char?(p)
            word_at?(chars, last, REGEX_KEYWORDS)
          elsif p == ')'
            condition_end?(chars, last)
          else
            false
          end
        end

        # Is the word whose last char is at `last` one of `words`, and no property?
        private def self.word_at?(chars : ByteChars, last : Int32, words : Array(String)) : Bool
          start = last
          while start > 0 && ident_char?(chars[start - 1])
            start -= 1
          end
          len = last - start + 1
          return false if start > 0 && chars[start - 1] == '.'
          words.any? do |kw|
            kw.bytesize == len && (0...len).all? { |k| chars[start + k] == kw.byte_at(k).unsafe_chr }
          end
        end

        # Does the `)` at `last` close an `if (…)` or its like? Read off the source, where a bracket in a
        # string counts too: it is then only taken for the division it was before. So is one behind more
        # brackets than a condition nests, which costs a body of nothing else (`)/)/`) the window each time.
        private def self.condition_end?(chars : ByteChars, last : Int32) : Bool
          depth = 0
          i = last
          stop = {last - CONDITION_WINDOW, 0}.max
          while i >= stop
            case chars[i]
            when ')'
              return false if (depth += 1) > CONDITION_DEPTH
            when '('
              if (depth -= 1) == 0
                i -= 1
                while i > stop && chars[i].ascii_whitespace?
                  i -= 1
                end
                return i >= 0 && ident_char?(chars[i]) && word_at?(chars, i, CONDITION_KEYWORDS)
              end
            end
            i -= 1
          end
          false
        end

        def self.ident_char?(ch : Char) : Bool
          ch.ascii_alphanumeric? || ch == '_' || ch == '$'
        end

        # Consume a regex literal: through its closing `/`, honoring `\` escapes and `[…]`
        # classes (a `/` inside a class does not close it), or up to a newline if unterminated.
        # Emitted verbatim on both sides — a regex body is code, not string content — so neither
        # view's offsets move. The flags after it are ordinary identifier chars.
        private def self.lex_regex(chars : ByteChars, i : Int32, n : Int32) : Int32
          i += 1
          in_class = false
          while i < n
            ch = chars[i]
            break if ch == '\n'
            i += 1
            if ch == '\\' && i < n && chars[i] != '\n'
              i += 1
            elsif ch == '['
              in_class = true
            elsif ch == ']'
              in_class = false
            elsif ch == '/' && !in_class
              break
            end
          end
          i
        end

        # Template-literal nesting recurses one frame per level (lex_string → lex_interpolation
        # → lex_string → …), and the depth is ATTACKER-CONTROLLED: it is just response-body text.
        # The recursion happens on the way IN, so no closing delimiters are needed — an
        # unterminated "`${" costs 3 bytes per level, and CLIENT_BODY_CAP / 3 = 87381 levels
        # lands past the ~87k frames an 8 MiB fiber stack holds. A Crystal stack overflow is a
        # FATAL SIGNAL, not a rescuable exception, so Analyzer's per-flow `rescue` cannot contain
        # it: one 256 KiB response body took the whole process down (proxy capture, TUI, CLI and
        # MCP alike). The body cap is not a defense here — it sits on the wrong side of the limit
        # — so the lexer caps the nesting itself.
        #
        # 64 is far past anything real: minifiers do not add template nesting and hand-written
        # code does not go beyond a handful of levels. Past it we blank the rest of the FRAGMENT
        # (see blank_rest) rather than stop descending in place — declining to recurse would let a
        # nested backtick close the enclosing template early and re-lex the remainder, the exact
        # desync lex_string exists to prevent. Blanking is offset-preserving and cannot desync;
        # the cost is that content past 64 levels of nesting is not analyzed, which is the safe
        # direction (a missed lead, never a false one).
        MAX_INTERP_DEPTH = 64

        # Blank every remaining char of the fragment (one space per byte, offsets preserved) and
        # return the end index, so the caller's `while i < n` loop terminates immediately. Both
        # projections blank here — past the depth cap neither view is trustworthy.
        private def self.blank_rest(chars : ByteChars, i : Int32, n : Int32, out_to : Sink) : Int32
          out_to.blank(i, n)
          n
        end

        # If chars[i] starts a // or /* */ comment, blank it (→ spaces, offsets preserved) and
        # return the index just past it; else nil. A comment is blanked in BOTH projections —
        # that is the one thing they agree on — and never recurses, so there is no `depth`.
        private def self.lex_comment_at(chars : ByteChars, i : Int32, n : Int32, out_to : Sink) : Int32?
          c = chars[i]
          if c == '/' && i + 1 < n && chars[i + 1] == '/'
            blank_line_comment(chars, i, n, out_to)
          elsif c == '/' && i + 1 < n && chars[i + 1] == '*'
            blank_block_comment(chars, i, n, out_to)
          end
        end

        # Consume a '…' / "…" / `…` literal, honoring \\ escapes: its CONTENTS are blanked into
        # the `code` side (delimiters kept) and copied verbatim into the `kept` side. Consuming
        # it in one pass is what stops an embedded `//` or `/*` inside the string from being read
        # as a comment. For a template literal a `${…}` interpolation is CODE, not string
        # content, so it is handed to lex_interpolation — which also keeps a NESTED template's
        # backtick from being mistaken for this template's closing delimiter (that would
        # terminate early and re-lex the real remainder, blanking a URL's // as a comment).
        private def self.lex_string(chars : ByteChars, i : Int32, n : Int32, out_to : Sink, depth : Int32) : Int32
          quote = chars[i]
          i += 1 # opening delimiter kept on both sides
          while i < n
            from = i
            i = chars.string_stop(i, quote)
            out_to.blank_code(from, i) if i > from # content blanked (incl. newlines inside a template), or kept
            break if i >= n
            ch = chars[i]
            if ch == '\\' && i + 1 < n
              stop = escape_end(chars, i, n)
              out_to.blank_code(i, stop) # escaped pair: blanked as two spaces, kept verbatim
              i = stop
            elsif ch == '\n' # never where a template stops
              # No string goes on over a line: the quote was an apostrophe (`<!-- browsers that don't`),
              # and what follows is code.
              break
            elsif quote == '`' && ch == '$' && i + 1 < n && chars[i + 1] == '{'
              i = lex_interpolation(chars, i, n, out_to, depth)
            elsif ch == quote
              i += 1 # closing delimiter kept on both sides
              break
            else
              out_to.blank_code(i, i + 1) # a `$` or a final `\` that is only content
              i += 1
            end
          end
          i
        end

        # Just past the `\` at `i` and what it escapes: one character, or a line's end of two.
        private def self.escape_end(chars : ByteChars, i : Int32, n : Int32) : Int32
          chars[i + 1] == '\r' && i + 2 < n && chars[i + 2] == '\n' ? i + 3 : i + 2
        end

        # Consume a template-literal `${…}` interpolation, tracking brace depth to find the
        # matching `}`. Its expression is CODE, so both projections keep it visible — the `code`
        # side so a source/sink keyword inside it survives (otherwise `innerHTML = `${location
        # .hash}`` loses its source and DOM-XSS misses it), the `kept` side because it was never
        # string content. They differ only on the delimiters: `code` blanks the `${` and the
        # matching `}` so source_reaching's /[;{}\n]/ statement-boundary scan does not truncate
        # the window at the interpolation, while `kept` copies them. Nested strings and comments
        # recurse through lex_string / lex_comment_at, so each side gets its own treatment there
        # too. `i` points at `$`.
        private def self.lex_interpolation(chars : ByteChars, i : Int32, n : Int32, out_to : Sink, depth : Int32) : Int32
          return blank_rest(chars, i, n, out_to) if depth >= MAX_INTERP_DEPTH
          out_to.blank_code(i, i + 2) # blank the '${' delimiter on the code side (offset-preserved)
          i += 2
          braces = 1
          last = i - 1 # the `{`: a `/` right after it opens a regex
          while i < n && braces > 0
            ch = chars[i]
            if ch == '{' || ch == '}'
              braces += ch == '{' ? 1 : -1
              out_to.blank_code(i, i + 1) if ch == '}' && braces == 0 # blank the OUTER closing '}'
              last = i
              i += 1
            elsif j = lex_comment_at(chars, i, n, out_to)
              i = j
            elsif j = lex_literal_at(chars, i, n, out_to, depth, last)
              i = j
              last = i - 1
            else
              last = i unless ch.ascii_whitespace?
              i += 1
            end
          end
          i
        end

        # If chars[i] starts a string, a template or a regex literal, consume it and return the index
        # past it; else nil. `depth` is the caller's own nesting, -1 at the top level. Inside an
        # interpolation the regex is what `${s.replace(/"/g,"&quot;")}` needs: read as code, its `"`
        # opened a string and blanked the rest of the script (Vue's production build has one).
        private def self.lex_literal_at(chars : ByteChars, i : Int32, n : Int32, out_to : Sink, depth : Int32, last : Int32) : Int32?
          if quote?(chars[i])
            stop = lex_string(chars, i, n, out_to, depth + 1)
          elsif chars[i] == '/' && regex_start?(chars, last)
            stop = lex_regex(chars, i, n)
          end
          out_to.literal(i, stop, chars[i]) if stop
          stop
        end

        # Blank a // comment through end-of-line (the terminating newline is left to the caller).
        private def self.blank_line_comment(chars : ByteChars, i : Int32, n : Int32, out_to : Sink) : Int32
          stop = chars.seek('\n'.ord.to_u8, i + 2)
          out_to.blank(i, stop)
          stop
        end

        # Blank a /* … */ comment, delimiters included.
        private def self.blank_block_comment(chars : ByteChars, i : Int32, n : Int32, out_to : Sink) : Int32
          star = chars.seek('*'.ord.to_u8, i + 2)
          while star < n && !(star + 1 < n && chars[star + 1] == '/')
            star += 1
            star = chars.seek('*'.ord.to_u8, star) unless star < n && chars[star] == '*' # a banner's run
          end
          stop = {star + 2, n}.min
          out_to.blank(i, stop)
          stop
        end

        # DOM-XSS suspects in one STRIPPED script: {source label, sink label} for every sink
        # occurrence that has a taint source in the same statement (bounded by ;{} / newline
        # within WINDOW chars each side). Empty when no sink co-occurs with a source.
        # `kept` is the same script with string contents intact, read for the literal a navigation's
        # URL opens with. `trusted` finds the message handlers that check their sender: what they read is
        # not the attacker's.
        def self.source_sink_pairs(code : String, sources = source_spans(code), kept : String? = nil,
                                   trusted : TrustedSpans? = nil, sieve : TextSieve::Sieve? = nil) : Array({String, String})
          pairs = [] of {String, String}
          # Whole-script source INDEX, which is also the prefilter. A sink can only pair with a
          # source that exists SOMEWHERE in the script, so a bundle with no source at all cannot
          # produce a pair no matter how many sinks it carries — and a minified SPA/jQuery bundle
          # carries thousands (`.html(`, `.innerHTML=`, `setTimeout(`). Without this, that bundle
          # paid the full sink walk to return []: measured 230ms per flow, on the fiber the passive
          # scan shares with the proxy. 14 whole-body passes instead ⇒ 1.0ms (228×).
          #
          # This used to be a bare `SOURCES.any?(&.matches?(code))` and the per-sink window test
          # then re-ran all 14 SOURCE regexes over two freshly-allocated window strings. On a
          # bundle with thousands of sink hits that is the dominant cost of the whole passive
          # scan: 14 patterns × 2 sides × N hits PCRE calls, plus 2N transient strings. Scanning
          # each source ONCE up front for its match POSITIONS turns every one of those into an
          # allocation-free binary search (see `source_reaching`).
          return pairs if sources.empty?
          twin = kept.try { |k| Twin.new(code.to_slice, k.to_slice) }
          judged = walked = 0
          live = LiveSources.new(code, sources, trusted)
          # Only the code near a source is searched: a bundle has thousands of sinks and tens of sources.
          near = near(code, sources)
          JsScan.sinks.each do |(sink_re, sink_label)|
            next if absent?(sieve, sink_re)
            found = Set({String, String}).new
            # `scan`, NOT a `while m = sink_re.match(code, pos)` loop: re-entering `match` with a
            # start offset is ~515× slower than one `scan` walk for the SAME matches and the SAME
            # allocation (74.00ms vs 143.64µs over 2448 hits in a 256 KiB body — pure CPU inside
            # the match call; `match_at_byte_index` is just as slow, so it is not char↔byte
            # conversion). `scan` yields the same MatchData, so begin/end are unchanged.
            free = !PAGE_NAVIGATION.includes?(sink_label)
            each_sink(near, sink_re) do |from, to, text|
              next unless free || navigates?(code.to_slice, from, sink_label, text)
              # The statement is walked only where a source stands near enough to be in it.
              next unless source_within?(live.index, from - WINDOW, from, to, to + WINDOW)
              return pairs if (walked += 1) > MAX_WALKED
              next unless source_beside?(code, live.index, from, to)
              return pairs if (judged += 1) > MAX_JUDGED
              next unless pair = source_taken(code, twin, live, from, to, sink_label, text)
              pairs << pair if found.add?(pair)
              break if found.count { |(label, _)| !label.ends_with?(ENCODED) } == live.index.size
            end
          end
          pairs
        end

        # Sinks with a source in their statement that one script has judged. A bundle has tens; a
        # hostile run of `.html(location.hash,` stalled the proxy's fiber (P6).
        MAX_JUDGED = 512
        # Sinks with a source near them whose statement is walked to tell whether it is in it.
        MAX_WALKED = 8192

        DECLARATIONS = {"const", "let", "var"}.map(&.to_slice)
        WINDOW_NAMES = {"window", "$window", "document", "self", "top", "parent", "globalThis", "opener", "contentWindow"}.map(&.to_slice)

        # The source that the sink matched at [from, to) takes, when it does anything with it, and what the sink is.
        private def self.source_taken(code : String, twin : Twin?, live : LiveSources, from : Int32, to : Int32,
                                      label : String, text : String) : {String, String}?
          return unless sink = named_sink(live, code.to_slice, twin, label, from, to, text)
          live.find { |index| source_reaching(code, twin, index, from, to, sink) }.try { |source| {source_name(source), sink} }
        end

        # Is the `location` at `from` the browser's? A variable of that name is not, nor is a
        # property of some other object (`this.location = H.fromUrl(location.href)`, a router).
        # `x.location.href =` and `.replace(` keep any receiver but `this`: only the bare
        # assignment is a shape an ordinary object shares.
        private def self.navigates?(bytes : Bytes, from : Int32, sink : String, text : String) : Bool
          return true if sink == NAV_OPEN
          floor = {from - WINDOW, 0}.max
          if from > floor && bytes[from - 1] == '.'.ord
            return true if from - 1 > floor && bytes[from - 2] == ']'.ord # `frames[0].location`
            return !word_before?(bytes, floor, from - 1, "this".to_slice) if sink == NAV_CALL || text.includes?(".href")
            return WINDOW_NAMES.any? { |name| word_before?(bytes, floor, from - 1, name) }
          end
          DECLARATIONS.none? { |word| word_before?(bytes, floor, from, word) }
        end

        # Is the bare `location` at `from` one of several variables declared in front of it
        # (`var dest,content,location;`), in a block still open there? Outside of one, a page's
        # `var location` is the browser's.
        class_getter listed_location : Regex { Utf8.tolerant(/(?:\A|[;{}()])\s*+(?:var|let|const)\s(?:[^;{}()\[\],]++|,(?!\s*location\s*[,;=])|\[[^\[\]]*+\])*+,\s*location\s*[,;=]/) }
        LISTED_WINDOW = 2000

        private def self.own_location?(bytes : Bytes, from : Int32, text : String) : Bool
          return false if text.includes?(".href") || (from > 0 && bytes[from - 1] == '.'.ord)
          near = {from - LISTED_WINDOW, 0}.max
          declared = Utf8.text(bytes[near, from - near]).scan(listed_location).map { |m| near + m.byte_end(0) }
          !declared.empty? && declared_around?(bytes, near, from, declared)
        end

        # Is one of the places `declared`, in order, in a block that is open at `from`? Walks back from
        # there once, with the blocks that were left behind it: only outside of those a declaration
        # counts, and so does the brace that opens its block.
        private def self.declared_around?(bytes : Bytes, near : Int32, from : Int32, declared : Array(Int32)) : Bool
          mine, left = false, 0
          (from - 1).downto(near) do |at|
            while declared.last?.try(&.>(at))
              declared.pop
              mine = true if left == 0
            end
            case bytes[at]
            when '}'.ord then left += 1
            when '{'.ord
              return true if mine && left == 0
              left = {left - 1, 0}.max
            end
          end
          false
        end

        # Request-building sinks for client-side path traversal (CSPT): a taint source in the URL
        # argument re-points a same-origin request with the victim's credentials. Kept apart from
        # SINKS because DomXss labels everything it pairs as XSS. The third field is which
        # top-level argument holds the URL (XHR's `open(method, url)` is the one at index 1), and
        # `window.open` is excluded from `.open(` — it is a navigation sink, and SINKS has it.
        class_getter request_sinks : Array({Regex, String, Int32}) do
          ([
            # Not the method of an object made on the spot, but that of `(window||self)`.
            {/\bfetch\s*\((?:(?<!\)\.fetch\()|(?<=window\)\.fetch\(|self\)\.fetch\())/, "fetch", 0},
            {/(?<!window)\.open\s*\(/, "XMLHttpRequest.open", 1},
            {/\baxios(?:\.(?:get|post|put|patch|delete|request))?\s*\(/, "axios", 0},
            {/(?:\$|\bjQuery)(?:\.get|\.post)\s*\(/, JQUERY_AJAX, 0},
            # jQuery is `e` or `i()` in a bundle, and these two names are its own.
            {/ajax(?<=\.ajax)\s*\(/, JQUERY_AJAX, 0},
            {/getJSON(?<=\.getJSON)\s*\(/, JQUERY_AJAX, 0},
            {/\bnew\s+Request\s*\(/, "Request", 0},
            # `$("#box").load(url)`, whose answer goes into the page. `$(window).load(function(){…})` waits for
            # the page.
            {/\.load\s*\((?<=\)\.load\()(?!\s*+(?:async\b\s*+)?(?:function\b|(?:\([\w$,\s]*+\)|[\w$]++)\s*+=>))/, JQUERY_LOAD, 0},
          ] of {Regex, String, Int32}).map { |(re, label, arg)| {Utf8.tolerant(re), label, arg} }
        end

        # The `.open(` sink counts only in a script that names XMLHttpRequest. A regex, not
        # `String#includes?`: PCRE's literal search is ~60× faster on a 256 KiB bundle (5µs vs
        # 327µs), and this gate runs on every script with no request sink at all.
        class_getter xhr : Regex { Utf8.tolerant(/XMLHttpRequest/) }

        # SPA router values: a path segment the router hands the component, so as tainted for
        # CSPT as `location.pathname`. Deliberately NOT in SOURCES — a router param assigned to
        # innerHTML is a weaker XSS lead than this list's precision for request URLs, and adding
        # them there would change every dom_xss result. Appended after SOURCES, so a URL argument
        # that also names a SOURCES entry is labelled by that entry.
        class_getter router_sources : Array({Regex, String}) do
          ([
            {/\buseParams\s*+\)?\s*+\(/, "useParams()"}, # `(0,r.useParams)()` in a bundle
            {/\broute\.params\b/, "route.params"},
            {/\bmatch\.params\b/, "match.params"}, # React Router 4 and 5
            # Angular's, and AngularJS's.
            {/\bsnapshot\.(?:params|paramMap|queryParams|queryParamMap)\b/, "route.snapshot"},
            {/\$(?:route|state)Params\b/, "$routeParams"},
            {/\brouter\.query\b/, "router.query"},
            {/\bsearchParams\.get\s*\(/, "searchParams.get()"},
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # Sources that are the whole current URL. Re-requesting it (`fetch(location.href)`, a
        # PJAX refresh) goes nowhere the navigation did not already go; it takes an app-chosen
        # path around it (`+` or a template) to traverse.
        WHOLE_URL = Set{"location.href", "document.URL", "document.documentURI", "document.baseURI", "document.location"}
        # Those that a navigation may go to whole.
        WHOLE_LINK = WHOLE_URL | Set{"document.referrer"}

        # SOURCES entries that are not URL-controlled, so not CSPT sources: a cookie or a stored
        # value is not something a link can set.
        NOT_URL = Set{"document.cookie", "web storage"}

        # Request calls of one kind read per script: real bundles have tens, and a hostile run of
        # `fetch({` stalled the proxy's fiber (P6).
        MAX_SINK_HITS = 512

        # CSPT suspects in one STRIPPED script: {source label, sink label} for every request sink
        # whose URL argument holds a taint source not wrapped in `encodeURIComponent(…)`. Only the
        # URL counts: a source in the options (`{body: location.search}`), or in a config object
        # outside its `url:` key, is not CSPT. `encodeURI` is NOT a sanitizer here — it leaves `/`
        # and `.` alone, so `../` survives it. `sources` is the script's `source_spans`, shared
        # with DomXss through `Context#client_source_index`. `messages` says the script listens
        # for postMessage; without it `e.data` is far likelier a response (`axios(…).then(e=>…)`).
        # `kept` is the same script with string contents intact (`strip_comments`): a source after
        # a literal `?` lands in the query, where `../` re-points nothing.
        def self.request_source_pairs(code : String, sources = source_spans(code), messages = false,
                                      kept : String? = nil, trusted : TrustedSpans? = nil,
                                      sieve : TextSieve::Sieve? = nil) : Array({String, String})
          pairs = [] of {String, String}
          all = nil
          twin = kept.try { |k| Twin.new(code.to_slice, k.to_slice) }
          JsScan.request_sinks.each do |(sink_re, sink_label, arg)|
            next if no_sink?(code, sink_re, arg, sieve)
            found = hits = 0
            # End of the last URL span read: a call nested in it was already read (keeps the walk
            # linear). Only the URL span: a call in a config's `success:` callback is its own request.
            past = 0
            code.scan(sink_re) do |m|
              next if m.byte_begin(0) < past
              break if (hits += 1) > MAX_SINK_HITS
              next if other_load?(sink_label, code.to_slice, m.byte_begin(0))
              # Router sources are scanned on the first sink hit, so a script with no request
              # sink pays nothing for them, and one with no source at all returns here.
              all ||= LiveSources.new(code, sources.reject { |(_, label)| no_path?(label) || (!messages && label == MESSAGE_DATA) } +
                                            router_spans(code, sieve), trusted)
              return pairs if all.index.empty?
              lo, hi = argument_span(code, m.byte_end(0), arg)
              lo, hi = config_url_span(code, twin, lo, hi)
              past = hi if lo < hi
              parts = path_parts(code, twin, lo, hi)
              next unless label = all.find { |index| first_of(parts) { |part| url_source(code, index, lo, part) } }
              pair = {source_name(label), sink_label}
              next if pairs.includes?(pair)
              pairs << pair
              break if (found += 1) == all.index.size # every label already paired with this sink
            end
          end
          pairs
        end

        JQUERY_AJAX = "jQuery.ajax"
        JQUERY_LOAD = "jQuery.load"
        JQUERY      = "jQuery".to_slice

        # Is what a place with this label reads nothing that a link sets, or a text that is no path?
        private def self.no_path?(label : String) : Bool
          NOT_URL.includes?(label) || label.ends_with?(MIXED)
        end

        # The second argument is that of `.open(`, which is a request only next to XMLHttpRequest.
        private def self.no_sink?(code : String, sink : Regex, arg : Int32, sieve : TextSieve::Sieve?) : Bool
          absent?(sieve, sink) || (arg == 1 && !JsScan.xhr.matches?(code))
        end

        # Is the `.load(` at `at` not jQuery's?
        private def self.other_load?(label : String, bytes : Bytes, at : Int32) : Bool
          label == JQUERY_LOAD && !jquery?(bytes, at)
        end

        # The `(` of the `)` at `at`, not before `floor`.
        private def self.open_of(bytes : Bytes, at : Int32, floor : Int32) : Int32?
          depth = 0
          at.downto(floor) do |i|
            depth += 1 if bytes[i] == ')'.ord
            return i if bytes[i] == '('.ord && (depth -= 1) == 0
          end
          nil
        end

        # Do the calls that end at `at` begin with `$(…)`, as in `$("#box").empty()`? A minifier leaves `$` a
        # name of one or two letters. `new THREE.TextureLoader()` is something else.
        private def self.jquery?(bytes : Bytes, at : Int32) : Bool
          floor = {at - WINDOW, 0}.max
          while at > floor && bytes[at - 1] == ')'.ord
            at = open_of(bytes, at - 1, floor) || return false
            start = word_start(bytes, at, floor)
            unless start > floor && bytes[start - 1] == '.'.ord
              word = bytes[start, at - start]
              return false if bytes[at + 1].unsafe_chr.ascii_number? # a bundler's `n(1234)`
              return (word.size.in?(1..2) || word == JQUERY) && !word_before?(bytes, floor, start, "new".to_slice)
            end
            at = start - 1
          end
          false
        end

        private def self.first_of(parts : Array(UrlPart), & : UrlPart -> String?) : String?
          parts.each { |part| yield(part).try { |found| return found } }
        end

        # A part of the path that a URL builds. `template` is where the value sits that a template opens with.
        private record UrlPart, from : Int32, stop : Int32, template : Int32?

        # The first source (in `all`'s order) whose value lands unencoded in `part` of the URL that starts at
        # `lo`, or nil.
        private def self.url_source(code : String, all : SourceIndex, lo : Int32, part : UrlPart) : String?
          bytes = code.to_slice
          hi = part.stop
          calls = nil
          all.each do |(spans, label)|
            whole_url = WHOLE_URL.includes?(label)
            query = label.in?("location.search", "location.hash")
            each_span_in(spans, part.from, hi) do |b, e|
              calls ||= calls_in(bytes, lo, hi)
              own = part.template.try { |t| names_only?(bytes, t, b) } || !prefixed?(bytes, calls, lo, part.from, b)
              own &&= part.from == lo || !side_prefixed?(bytes, lo, part.from)
              next if whole_url && own && !own_part_taken?(bytes, lo, b, e, skip_space(bytes, e, hi), hi)
              next if query && whole_query?(bytes, b, e, lo)
              return label if reach(bytes, nil, calls, Use::Request, label, lo, b, e, hi).yes?
            end
          end
          nil
        end

        # Where the URL span [lo, hi) is a template that opens with a value, that value:
        # `fetch(`${location.pathname}?page=2`)`. `strip` blanks its "`${" like an app's prefix.
        private def self.value_template(code : String, twin : Twin?, lo : Int32, hi : Int32) : Int32?
          i = skip_space(code.to_slice, lo, hi)
          return nil unless twin && i < hi && code.to_slice[i] == '`'.ord && twin.text_at(i, 3) == "`${"
          skip_space(code.to_slice, i + 1, hi)
        end

        # What of the URL span [lo, hi) builds the path: all in front of the first `?` inside a string or
        # template literal (blank in `code`, kept in `kept`). A `&page=` says that the `?` is in what
        # stands in front of it. Neither says anything of the other side of a `?:`, where the path goes on.
        private def self.path_parts(code : String, twin : Twin?, lo : Int32, hi : Int32) : Array(UrlPart)
          return [UrlPart.new(lo, hi, nil)] unless twin
          parts = [] of UrlPart
          c = code.to_slice
          i = lo
          template = value_template(code, twin, lo, hi)
          while i < hi && parts.size < MAX_PARTS
            # A blank is ASCII, so it starts a char and `kept_at` lands on its twin exactly.
            if c[i] == ' '.ord && in_query?(twin.kept, twin.kept_at(i))
              parts << UrlPart.new(lo, i, template)
              i = other_side(c, i, hi) || return parts
              lo = i + 1
              template = value_template(code, twin, lo, hi)
            end
            i += 1
          end
          parts << UrlPart.new(lo, hi, template)
        end

        # Is the `?:` whose other side starts at `from` joined to what stands in front of it, as in
        # `"/api"+(p?"/x?p="+p:location.pathname)`?
        private def self.side_prefixed?(bytes : Bytes, lo : Int32, from : Int32) : Bool
          depth = 0
          (from - 1).downto(lo) do |i|
            case bytes[i]
            when ')'.ord then depth += 1
            when '('.ord
              k = skip_space_back(bytes, i, lo)
              return true if depth == 0 && k > lo && bytes[k - 1] == '+'.ord
              depth -= 1 if depth > 0
            end
          end
          false
        end

        MAX_PARTS = 8

        # Where the `:` stands behind `i` that ends the side of a `?:` that `i` is in.
        private def self.other_side(c : Bytes, i : Int32, hi : Int32) : Int32?
          depth = open = 0
          while i < hi
            case c[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord then depth -= 1 if depth > 0
            when '?'.ord
              if c[i + 1]?.in?('?'.ord, '.'.ord)
                i += 1
              elsif depth == 0
                open += 1
              end
            when ':'.ord
              return i if depth == 0 && (open -= 1) < 0
            end
            i += 1
          end
        end

        private def self.in_query?(kept : Bytes, k : Int32) : Bool
          return true if kept[k]? == '?'.ord
          return false unless kept[k]? == '&'.ord
          stop = k + 1
          while stop - k < PARAM_NAME && (byte = kept[stop]?) && (ident_char?(byte.unsafe_chr) || byte.unsafe_chr.in?('-', '.', '[', ']', '%'))
            stop += 1
          end
          stop > k + 1 && kept[stop]? == '='.ord
        end

        PARAM_NAME = 64

        # `code` and `kept` hold the same chars (one emitted per consumed char), but not the same
        # bytes: a multi-byte char inside a literal is ONE blank in `code`. This walks both in
        # step to find a `code` byte offset's twin in `kept`. Sink hits arrive in order, so the
        # cursor moves forward and a script costs one walk; an earlier offset restarts it.
        private class Twin
          getter kept : Bytes
          property walks = 0 # that `arrives` took in the script
          @c = 0
          @k = 0

          def initialize(@code : Bytes, @kept : Bytes)
          end

          # The kept text at a `code` offset, `size` bytes of it at most.
          def text_at(off : Int32, size : Int32) : String
            k = {kept_at(off), @kept.size}.min
            Utf8.text(@kept[k, {size, @kept.size - k}.min])
          end

          # What of the code in [from, to) stands in its strings. The rest, and the `>` of a comparison in
          # it, is left out.
          def strings_in(from : Int32, to : Int32) : String
            k = kept_at(from)
            String.build(to - from) do |io|
              while from < to && k < @kept.size
                size = char_len(@kept[k])
                io.write(@kept[k, {size, @kept.size - k}.min]) if @code[from] == ' '.ord
                from += char_len(@code[from])
                k += size
              end
            end
          end

          def kept_at(off : Int32) : Int32
            return off if @code.size == @kept.size # no multi-byte literal char: same offsets
            @c = @k = 0 if off < @c // 2
            while @c > off
              @c = char_before(@code, @c)
              @k = char_before(@kept, @k)
            end
            while @c < off && @k < @kept.size
              @c += char_len(@code[@c])
              @k += char_len(@kept[@k])
            end
            @k
          end

          private def char_before(bytes : Bytes, i : Int32) : Int32
            i -= 1
            while i > 0 && bytes[i] & 0xC0 == 0x80
              i -= 1
            end
            i
          end

          # Byte length of the UTF-8 sequence led by `b` (both sides are valid UTF-8).
          private def char_len(b : UInt8) : Int32
            b < 0xC0 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4
          end
        end

        # ROUTER_SOURCES occurrences in the same shape as `source_spans`, appended after it so a
        # SOURCES hit keeps its label.
        private def self.router_spans(code : String, sieve : TextSieve::Sieve?) : SourceIndex
          index = [] of {Array({Int32, Int32}), String}
          JsScan.router_sources.each do |(re, label)|
            next if absent?(sieve, re)
            spans = [] of {Int32, Int32}
            code.scan(re) { |m| spans << {m.byte_begin(0), m.byte_end(0)} }
            index << {spans, label} unless spans.empty?
          end
          index
        end

        # Byte span [lo, hi) of top-level argument `arg` of the call whose `(` ends just before
        # `from`: brackets are tracked so a nested `,` or `)` does not end it, and the walk stops
        # WINDOW bytes past `from` (the stripped code has no string contents to confuse it).
        private def self.argument_span(code : String, from : Int32, arg : Int32) : {Int32, Int32}
          bytes = code.to_slice
          ceil = {from + WINDOW, bytes.size}.min
          lo = from
          depth = 0
          i = from
          while i < ceil
            case bytes[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord
              break if depth == 0
              depth -= 1
            when ','.ord
              if depth == 0
                break if arg == 0
                arg -= 1
                lo = i + 1
              end
            end
            i += 1
          end
          arg == 0 ? {lo, i} : {i, i}
        end

        # A config-object URL argument (`$.ajax({url: …, data: …})`, `axios({…})`) narrowed to the
        # value of its top-level `url:` key, or to nothing when it has none (Backbone's
        # `coll.fetch({data: …})`). Any other argument is returned as is. Each property is
        # walked as one top-level "argument" of the object.
        private def self.config_url_span(code : String, twin : Twin?, lo : Int32, hi : Int32) : {Int32, Int32}
          bytes = code.to_slice
          i = skip_space(bytes, lo, hi)
          return {lo, hi} unless i < hi && bytes[i] == '{'.ord
          prop = i + 1
          while prop < hi
            _, e = argument_span(code, prop, 0)
            e = hi if e > hi
            k = skip_space(bytes, prop, e)
            if (stop = url_key_end(bytes, twin, k, e)) && (c = skip_space(bytes, stop, e)) < e && bytes[c] == ':'.ord
              return {c + 1, e}
            end
            break unless e < hi && bytes[e] == ','.ord
            prop = e + 1
          end
          {hi, hi}
        end

        # Just past the key at `k` when it is `url`, `"url"` or `'url'`. What a quote holds is blank in `code`.
        private def self.url_key_end(bytes : Bytes, twin : Twin?, k : Int32, e : Int32) : Int32?
          return k + URL_KEY.size if bytes[k, {URL_KEY.size, e - k}.min] == URL_KEY
          stop = k + URL_KEY.size + 1
          return unless twin && stop < e && bytes[k].in?('"'.ord, '\''.ord) && bytes[stop] == bytes[k]
          stop + 1 if twin.text_at(k + 1, URL_KEY.size).to_slice == URL_KEY
        end

        URL_KEY = "url".to_slice

        # Does the URL span that starts at `lo` put something in front of the source at `b`? The
        # page's own path with a suffix (`fetch(location.pathname + "?page=2")`) goes where the
        # navigation already went; behind an app's prefix, it traverses. A prefix is also an argument
        # before it (`join("/api", location.pathname)`).
        #
        # `location.origin+` in front says nothing: the page's own path starts there anyway. Nor does the
        # `"".concat(` Babel writes for a template.
        #
        # `from` is where the side of a `?:` starts that `b` is in, or the URL's own start `lo`.
        private def self.prefixed?(bytes : Bytes, calls : Array(Call), lo : Int32, from : Int32, b : Int32) : Bool
          start = from
          own_origin.match(Utf8.text(bytes[from, {b - from, ORIGIN_WINDOW}.min])).try { |m| start += m[0].bytesize }
          (start...b).any? { |i| bytes[i].in?('+'.ord, '`'.ord) } ||
            calls.any? do |call|
              call.open >= lo && !(from <= call.open < start) && call.holds?(b) && (call.comma.try { |comma| comma < b } || word_before?(bytes, lo, call.open, CONCAT))
            end
        end

        CONCAT = "concat".to_slice

        class_getter own_origin : Regex { Utf8.tolerant(/\A\s*(?:(?:""|'')\s*\.\s*concat\s*\(\s*)?(?:(?:[\w$]+\??\.)*location\??\.origin\s*(?:\+|\)\s*\.\s*concat\s*\(\s*))?/) }
        ORIGIN_WINDOW = 80

        # Nothing but the names a source is reached through: `window.` before `location.pathname`.
        private def self.names_only?(bytes : Bytes, from : Int32, to : Int32) : Bool
          (from...to).all? { |k| bytes[k] == '.'.ord || ident_char?(bytes[k].unsafe_chr) }
        end

        URL_SEARCH_PARAMS = "URLSearchParams".to_slice

        # Is the `location.search` (or `.hash`) at [b, e) appended whole? It starts with `?` (`#`),
        # so it can only land in the query (the fragment, which no request sends), never the path. It counts when a value is taken out of it
        # (`.slice(1)`, `[…]`) or it feeds `URLSearchParams(…)` (whose `.get` is the value).
        private def self.whole_query?(bytes : Bytes, b : Int32, e : Int32, lo : Int32) : Bool
          k = skip_space(bytes, e, bytes.size)
          return false if k < bytes.size && (bytes[k] == '.'.ord || bytes[k] == '['.ord)
          k = b - 1
          while k >= lo && bytes[k].unsafe_chr.ascii_whitespace?
            k -= 1
          end
          !(k >= lo && bytes[k] == '('.ord && word_before?(bytes, lo, k, URL_SEARCH_PARAMS))
        end

        # The bytes that end a statement, hence bound a source↔sink window: ';' '{' '}' '\n'.
        # Held as BYTES, and the window walk below is a direct byte scan outward from the sink —
        # NOT `String#rindex`/`index` over a substring. Two reasons: `String#rindex(Regex)` walks
        # the whole subject FORWARD keeping the last match and allocates a MatchData per boundary,
        # and taking the `pre`/`post` substrings at all is what made this quadratic on a non-ASCII
        # script. The scan stops at the first boundary in each direction, so it touches at most
        # WINDOW bytes per side and allocates nothing — and this runs once per sink occurrence.
        BOUNDS  = {0x3Bu8, 0x7Bu8, 0x7Du8, NEWLINE}
        NEWLINE = 0x0Au8

        # …except a newline next to one of these, where a formatter broke the line:
        # `el.innerHTML =\n  "<b>" +\n  location.hash`.
        GOES_ON_AFTER = "=(+,?:&|".to_slice
        GOES_ON_WITH  = "+?:&|).".to_slice

        # {byte spans, label} per source with an occurrence; see `source_spans`.
        alias SourceIndex = Array({Array({Int32, Int32}), String})

        # Every taint SOURCE occurrence in the script, as BYTE spans, in SOURCES order. Scanned
        # once per script — the index `source_reaching` binary-searches instead of re-running
        # the source patterns per sink occurrence. Fewer scans than there are SOURCES entries:
        # the ones sharing a literal prefix are found by the factored SOURCE_SCANS passes and
        # bucketed by capture (see SOURCE_SCANS), the rest by SOLO_SOURCES. Sources with no
        # occurrence are dropped, so a script carrying one source pays one entry, not thirteen;
        # an empty result is exactly the old `SOURCES.any?` prefilter's "no source anywhere"
        # verdict.
        #
        # `scan` yields NON-OVERLAPPING matches left to right, so within one entry both `begin` and
        # `end` are strictly increasing — the property `span_within?` binary-searches on.
        #
        # `sieve` is one read over a text that holds `code` (`Context#sieve`): it knows most of these
        # patterns are not in there without a pass for each.
        def self.source_spans(code : String, sieve : TextSieve::Sieve? = nil) : SourceIndex
          # One bucket per SOURCES entry, filled by the factored scans below and then emitted in
          # SOURCES order. `scan` walks left to right and never overlaps, so appending in scan
          # order leaves every bucket ascending in both begin and end — the property
          # `span_within?` binary-searches on — and a bucket fed by several alternatives of one
          # factored regex (location.href / location.pathname) inherits it as a subsequence.
          buckets = Array(Array({Int32, Int32})).new(JsScan.sources.size) { [] of {Int32, Int32} }
          JsScan.source_scans.each do |(re, slot_of)|
            next if absent?(sieve, re)
            code.scan(re) do |m|
              next unless slot = slot_of[m[1]]?
              buckets[slot] << {m.byte_begin(0), m.byte_end(0)}
            end
          end
          buckets[LOCATION_SLOT].sort! # two of the scans fill it
          JsScan.solo_sources.each do |slot|
            re, label = JsScan.sources[slot]
            next if absent?(sieve, re)
            next add_named(code, JsScan.message_data_scan, buckets[slot]) if label == MESSAGE_DATA
            next add_named(code, JsScan.from_the_end[label], buckets[slot]) if JsScan.from_the_end.has_key?(label)
            code.scan(re) { |m| buckets[slot] << {m.byte_begin(0), m.byte_end(0)} }
          end
          JsScan.sources.index { |(_, label)| label == MESSAGE_DATA }.try { |slot| add_message_data(code, buckets[slot], sieve) }
          index = [] of {Array({Int32, Int32}), String}
          buckets.each_with_index do |spans, slot|
            index << {spans, JsScan.sources[slot][1]} unless spans.empty?
          end
          index
        end

        # Does `sieve`, one read over a text that holds the script, know that `re` is not in there?
        def self.absent?(sieve : TextSieve::Sieve?, re : Regex) : Bool
          !sieve.nil? && !sieve.may?(re)
        end

        # Each match of `re`, which opens inside a name, from where that name starts: `e.data` by the names
        # of MESSAGE_VARS, as the SOURCES pattern would span it.
        private def self.add_named(code : String, re : Regex, spans : Array({Int32, Int32})) : Nil
          bytes = code.to_slice
          code.scan(re) do |m|
            start = m.byte_begin(0)
            while start > 0 && (bytes[start - 1].unsafe_chr.ascii_alphanumeric? || bytes[start - 1] == '_'.ord)
              start -= 1
            end
            spans << {start, m.byte_end(0)}
          end
        end

        # `t.data` in `addEventListener("message",t=>{…})`: whatever a minifier named the event, inside
        # its handler. Added to `spans`, kept in order. Only a window's: a WebSocket, a Worker or an
        # EventSource has one fixed peer.
        private def self.add_message_data(code : String, spans : Array({Int32, Int32}), sieve : TextSieve::Sieve?) : Nil
          return if absent?(sieve, JsScan.data_member) || !JsScan.data_member.matches?(code)
          known = spans.size
          bytes = code.to_slice
          handlers = 0
          JsScan.message_handlers.each do |(re, gate)|
            next if absent?(sieve, re) || gate.try(&.matches?(code)) == false
            code.scan(re) do |m|
              name = m[1]? || m[2]? || next
              next if MESSAGE_VARS.includes?(name) || !window?(receiver_before(bytes, m.byte_begin(0)))
              break if (handlers += 1) > MAX_HANDLERS
              add_event_data(bytes, name.to_slice, m.byte_end(0), spans)
            end
          end
          spans.sort!.uniq! if spans.size > known
        end

        # Each `word.data` in the handler whose body starts at `from`.
        private def self.add_event_data(bytes : Bytes, word : Bytes, from : Int32, spans : Array({Int32, Int32})) : Nil
          to = handler_end(bytes, from)
          Utf8.text(bytes[from, to - from]).scan(JsScan.data_member) do |data|
            at = from + data.byte_begin(0)
            next unless word_before?(bytes, from, at, word) && bytes[at - word.size - 1] != '.'.ord
            spans << {at - word.size, at + data[0].bytesize}
          end
        end

        # Does `re` match `kept` (comments blanked) anywhere but inside a string, where the match opens on
        # a blank of `stripped`? A page of documentation carries its examples as data.
        def self.live_match?(re : Regex, kept : String, stripped : String) : Bool
          return re.matches?(kept) unless kept.bytesize == stripped.bytesize
          live = stripped.to_slice
          kept.scan(re) { |m| return true unless live[m.byte_begin(0)] == ' '.ord }
          false
        end

        # What `addEventListener` / `onmessage` may hang off and still be a window. Everything else
        # with a `message` event (WebSocket, Worker, MessagePort, BroadcastChannel, EventSource, a
        # service worker container) has one fixed peer, so there is no origin to check.
        WINDOWS = {"window", "globalThis", "self", "top", "parent", "frames"}

        def self.window?(receiver : String?) : Bool
          receiver.nil? || WINDOWS.includes?(receiver)
        end

        # The name in front of the `.addEventListener` / `.onmessage` whose own name starts at `pos`:
        # nil for a bare call, "" for something that is not a plain name (`frames[0].`, `port().`).
        # Walks back over bytes, so the pattern that found it keeps the literal PCRE skips ahead on.
        #
        # `messageEvent` is an argument: of the snippet's bare `eventer(messageEvent, …)`, or of any emitter
        # (`socket.on(messageEvent, …)`), whose own receiver counts.
        def self.receiver_before(bytes : Bytes, pos : Int32) : String?
          receiver_span(bytes, pos).try { |(start, stop)| String.new(bytes[start, stop - start]) }
        end

        # The same with what it is a member of, `this.win`.
        def self.receiver_path(bytes : Bytes, pos : Int32) : String?
          receiver_span(bytes, pos).try do |(first, stop)|
            start = path_start(bytes, first, 0)
            String.new(bytes[start, stop - start])
          end
        end

        private def self.receiver_span(bytes : Bytes, pos : Int32) : {Int32, Int32}?
          i = skip_space_back(bytes, pos, 0)
          if bytes[pos, {MESSAGE_EVENT.size, bytes.size - pos}.min] == MESSAGE_EVENT
            return {i, i} unless i > 0 && bytes[i - 1] == '('.ord
            i = skip_space_back(bytes, word_start(bytes, skip_space_back(bytes, i - 1, 0), 0), 0)
          end
          return nil unless i > 0 && bytes[i - 1] == '.'.ord
          stop = skip_space_back(bytes, i - 1, 0)
          stop -= 1 if stop > 0 && bytes[stop - 1] == '?'.ord # `window?.addEventListener`
          {word_start(bytes, stop, 0), stop}
        end

        private MESSAGE_EVENT = "messageEvent".to_slice

        # Is the value at `pos` what `name` is set to, `name = …`?
        def self.assigned_to?(bytes : Bytes, pos : Int32, name : String) : Bool
          i = skip_space_back(bytes, pos, 0)
          return false unless i > 0 && bytes[i - 1] == '='.ord
          i = skip_space_back(bytes, i - 1, 0)
          bytes[word_start(bytes, i, 0)...i] == name.to_slice
        end

        # Where the function whose body starts at `from` ends: its `}`, or for an arrow's bare
        # expression the `)`, `,` or `;` after it. `window` bytes on at most.
        def self.handler_end(bytes : Bytes, from : Int32, window : Int32 = HANDLER_WINDOW) : Int32
          stop = {from + window, bytes.size}.min
          block = (i = skip_space(bytes, from, stop)) < stop && bytes[i] == '{'.ord
          depth = 0
          (from...stop).each do |k|
            case bytes[k]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord
              depth -= 1
              return k if depth < 0 || (block && depth == 0)
            when ','.ord, ';'.ord then return k if depth == 0
            end
          end
          stop
        end

        HANDLER_WINDOW = 2000
        MAX_HANDLERS   =   64

        # Does a name declared at `start` stand for that at `at`? In front of it, one whose block is
        # still open there. Behind it, one of the same block or of one around it (`function` and `var`
        # are hoisted).
        def self.in_scope?(live : Bytes, start : Int32, at : Int32) : Bool
          return !block_left?(live, start, at) if start < at
          depth = 0
          (at...start).each do |k|
            case live[k]
            when '{'.ord then depth += 1
            when '}'.ord then depth = {depth - 1, 0}.max
            end
          end
          depth == 0
        end

        # Does the block that `from` stands in close before `to`? What it declares is gone there.
        private def self.block_left?(bytes : Bytes, from : Int32, to : Int32) : Bool
          depth = 0
          (from...to).each do |k|
            case bytes[k]
            when '{'.ord then depth += 1
            when '}'.ord then return true if (depth -= 1) < 0
            end
          end
          false
        end

        # Does `spans` hold an occurrence lying ENTIRELY within [a, b)? Binary-searches for the
        # first span beginning at/after `a`; because the spans are non-overlapping and ordered,
        # that one also has the SMALLEST end among the candidates, so it alone decides.
        #
        # Full containment is what the old two-slice test meant: a source straddling the window
        # edge was cut by the slice and could not match there either.
        private def self.span_within?(spans : Array({Int32, Int32}), a : Int32, b : Int32) : Bool
          lo = 0
          hi = spans.size
          while lo < hi
            mid = (lo + hi) // 2
            if spans[mid][0] < a
              lo = mid + 1
            else
              hi = mid
            end
          end
          return false if lo >= spans.size
          spans[lo][1] <= b
        end

        # Yields the spans lying entirely within [a, z), in order.
        private def self.each_span_in(spans : Array({Int32, Int32}), a : Int32, z : Int32, & : Int32, Int32 ->) : Nil
          i = spans.bsearch_index { |(b, _)| b >= a } || return
          while (span = spans[i]?) && span[1] <= z
            yield span[0], span[1]
            i += 1
          end
        end

        # The statement around a sink matched at [from, to), as [start, end) byte offsets.
        private def self.statement_bounds(bytes : Bytes, from : Int32, to : Int32) : {Int32, Int32}
          floor = from - WINDOW
          floor = 0 if floor < 0
          ceil = to + WINDOW
          ceil = bytes.size if ceil > bytes.size
          # Statement start: the LAST boundary before the sink (else the window floor). Scanned as
          # raw bytes: every BOUNDS byte is ASCII, and a UTF-8 continuation byte is always >= 0x80,
          # so a byte scan can never match inside a multi-byte char.
          lo = floor
          i = from - 1
          while i >= floor
            if BOUNDS.includes?(bytes[i])
              lo = i + 1
              i = skip_space_back(bytes, i, floor) # the whole run of blank lines at once
              break unless bytes[lo - 1] == NEWLINE && broken_line?(bytes, i, lo, floor, from)
              lo = floor
            end
            i -= 1
          end
          # Statement end: the FIRST boundary after the sink (else the window ceiling).
          hi = ceil
          j = to
          while j < ceil
            if BOUNDS.includes?(bytes[j])
              hi = j
              j = skip_space(bytes, j, ceil)
              break unless bytes[hi] == NEWLINE && broken_line?(bytes, skip_space_back(bytes, hi, from), j, from, ceil)
              hi = ceil
            else
              j += 1
            end
          end
          {lo, hi}
        end

        # Is the newline between the code that ends at `stop` and the code after `next_at` inside a
        # statement? Whole within [lo, hi).
        private def self.broken_line?(bytes : Bytes, stop : Int32, next_at : Int32, lo : Int32, hi : Int32) : Bool
          return true if stop > lo && GOES_ON_AFTER.includes?(bytes[stop - 1])
          next_at = skip_space(bytes, next_at, hi)
          next_at < hi && GOES_ON_WITH.includes?(bytes[next_at])
        end

        # `source_within?` for the statement around the sink at [from, to).
        private def self.source_beside?(code : String, sources : SourceIndex, from : Int32, to : Int32) : Bool
          lo, hi = statement_bounds(code.to_slice, from, to)
          source_within?(sources, lo, from, to, hi)
        end

        # Is there a taint source in the statement [lo, hi) around the sink at [from, to)?
        # Offsets are BYTE offsets. Char-index slicing (`code[floor...from]`) is O(1) only while
        # the script is all-ASCII; one non-ASCII byte anywhere makes every `String#[]` walk from
        # the start, and this runs per sink occurrence — thousands of times in a minified bundle.
        # A single accented char in a regex literal (kept intact by `strip`, by design) is enough:
        # measured 9ms → 1765ms per flow, on the fiber the passive scan shares with the proxy.
        private def self.source_within?(sources : SourceIndex, lo : Int32, from : Int32, to : Int32, hi : Int32) : Bool
          # The statement is searched as the two sides AROUND the sink — [lo, from) and [to, hi) —
          # never as one span covering the sink's own matched text. A sink whose pattern CONTAINS
          # a source spelling would otherwise pair with itself: `location.href =` is a navigation
          # sink, and the `location.href` source matches those very bytes, so every ordinary
          # `location.href = "/dashboard"` in every SPA would have reported a DOM-XSS lead with
          # itself as the taint. Splitting is behaviour-identical for the sinks that came before
          # (none of `.innerHTML=`, `document.write(`, `eval(`, `.html(` contains a source), and a
          # source really inside the sink's arguments still sits in the POST side, which is where
          # `document.write(document.URL)` has always been read from.
          #
          # Answered against the precomputed span index (`source_spans`) rather than by slicing the
          # two sides out and re-running the SOURCE patterns on them. Same verdict — a source
          # matches a side exactly when one of its occurrences lies entirely within that side's
          # byte range — and it keeps SOURCES order, so the label reported for a window holding
          # several sources is the one the slice-and-match version reported. What it drops is the
          # per-occurrence cost: two String allocations and up to 28 PCRE calls per sink hit, on
          # the fiber the passive scan shares with the proxy.
          #
          # (The slices also had to be `scrub`bed, because a window edge can land mid-char and
          # invalid UTF-8 makes PCRE raise. Nothing is handed to PCRE here, so that is moot —
          # and it was never a correctness dimension: every SOURCE pattern is pure ASCII, so a
          # replacement char at an edge can neither create nor destroy a match.)
          sources.any? { |(spans, _)| span_within?(spans, lo, from) || span_within?(spans, to, hi) }
        end
      end
    end
  end
end
