require "bit_array"
require "../../utf8"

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
        class_getter script_block : Regex { Utf8.tolerant(/<script\b([^>]*)>([\s\S]*?)<\/script\s*>/i) }
        # A src= attribute (external script — its inline body is empty) or a non-executable
        # <script type> (data/template island, not JS).
        class_getter has_src : Regex { /\bsrc\s*=/i }
        class_getter non_js_type : Regex { /\btype\s*=\s*["']?\s*(?:application\/(?:json|ld\+json)|text\/(?:template|html|x-template|x-handlebars-template)|importmap|speculationrules)/i }

        # Character window (each side) used to bound a DOM-XSS source<->sink correlation to the
        # same statement. Large enough for a real one-liner, small enough to stay cheap and to
        # not bridge unrelated minified statements.
        WINDOW = 250

        # The label of an `e.data` source, which only a script with a message listener makes tainted.
        MESSAGE_DATA = "postMessage data"

        # DOM taint sources. Case-sensitive (JS identifiers are), each a fixed label used only
        # for a safe evidence string (never the tainted value itself).
        # The order of this list is SEMANTIC, not cosmetic: `source_in_window` walks it and
        # returns the FIRST entry with an occurrence in the window, so it is the priority with
        # which a statement carrying several sources is labelled. `source_spans` fills these
        # buckets with fewer scans than there are entries (see SOURCE_SCANS) but keeps this
        # order, so the label a window reports is unchanged.
        class_getter sources : Array({Regex, String}) do
          ([
            {/\blocation\.hash\b/, "location.hash"},
            {/\blocation\.search\b/, "location.search"},
            {/\blocation\.(?:href|pathname)\b/, "location.href"},
            {/\bdocument\.URL\b/, "document.URL"},
            {/\bdocument\.documentURI\b/, "document.documentURI"},
            {/\bdocument\.baseURI\b/, "document.baseURI"},
            {/\bdocument\.referrer\b/, "document.referrer"},
            {/\bdocument\.cookie\b/, "document.cookie"},
            {/\bdocument\.location\b/, "document.location"},
            {/\bwindow\.name\b/, "window.name"},
            {/\bhistory\.state\b/, "history.state"},
            {/\b(?:e|ev|evt|event|msg|message)\.data\b/, MESSAGE_DATA},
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
        # same spans — and `source_in_window`'s priority semantics are untouched.
        class_getter source_scans : Array({Regex, Hash(String, Int32)}) do
          ([
            {/\blocation\.(hash|search|href|pathname)\b/, {"hash" => 0, "search" => 1, "href" => 2, "pathname" => 2}},
            {/\bdocument\.(URL|documentURI|baseURI|referrer|cookie|location)\b/,
             {"URL" => 3, "documentURI" => 4, "baseURI" => 5, "referrer" => 6, "cookie" => 7, "location" => 8}},
          ] of {Regex, Hash(String, Int32)}).map { |(re, slots)| {Utf8.tolerant(re), slots} }
        end

        # SOURCES entries no SOURCE_SCANS group covers, scanned individually. DERIVED, not
        # written out: a hardcoded index list is a silent-failure shape here, because a new
        # SOURCES entry that nobody remembers to add would leave its bucket permanently empty —
        # that taint source simply stops producing pairs, with no compile error and no spec
        # failure (a per-label spec enumerates the labels that exist, so it stays green too).
        # Deriving it means the union always covers SOURCES by construction.
        class_getter solo_sources : Array(Int32) { (0...JsScan.sources.size).reject { |i| JsScan.source_scans.any? { |(_, slots)| slots.each_value.includes?(i) } } }

        # The navigation sinks' labels. A source reaches these only where it can choose the URL's
        # scheme or host; see `navigation_source`.
        NAV_ASSIGN = "location assignment"
        NAV_CALL   = "location.replace/assign"
        NAV_OPEN   = "window.open"

        # HTML/JS execution sinks. Each keys on a distinctive identifier so PCRE's first-byte
        # optimisation skips clean code fast (like body_leaks' per-pattern loop). Sinks whose
        # payload is normally a string (setTimeout/eval) still work post-strip: a `foo+source`
        # concatenation leaves `source` as code even after the string half is blanked.
        class_getter sinks : Array({Regex, String}) do
          ([
            {/\.(?:inner|outer)HTML\s*\+?=(?!=)/, "innerHTML"},
            {/\.insertAdjacentHTML\s*\(/, "insertAdjacentHTML"},
            {/\bdocument\.write(?:ln)?\s*\(/, "document.write"},
            {/\.srcdoc\s*=(?!=)/, "iframe.srcdoc"},
            {/\beval\s*\(/, "eval"},
            {/\bnew\s+Function\s*\(/, "Function"},
            {/\bset(?:Timeout|Interval)\s*\(/, "setTimeout/setInterval"},
            # With the prop's own `:{__html:` / `={{__html:`: a `{` ends a statement here, so without
            # it the value React code writes was outside the window.
            {/\bdangerouslySetInnerHTML\b(?:\s*[:=]\s*\{{1,2}\s*__html\s*:)?/, "dangerouslySetInnerHTML"},
            # `(?!\))` keeps the ARGUMENT-LESS form out: `$(el).html()` READS the markup, it does not
            # write it — the same distinction the `(?!=)` guards above draw between `=` and `==`.
            # `\s*` before it so a newline-wrapped argument still counts as a sink.
            {/\.html\s*\(\s*(?!\))/, "jQuery.html()"},
            # Navigation sinks. A tainted navigation target is how `javascript:`-URL XSS and
            # client-side open redirect both land, and neither is reachable through the HTML/eval
            # sinks above. The bare-`location` form deliberately also matches `document.location =`
            # and `window.location =` (the `\b` holds after the dot); `(?!=)` keeps `==`/`===` out.
            {/\b(?:window\.)?location(?:\.href)?\s*=(?!=)/, NAV_ASSIGN},
            {/\blocation\.(?:replace|assign)\s*\(/, NAV_CALL},
            {/\bwindow\.open\s*\(/, NAV_OPEN},
            # HTML-parsing sinks: both turn a string into live nodes, which is the same capability
            # as innerHTML once the result is inserted.
            {/\.createContextualFragment\s*\(/, "createContextualFragment"},
            {/\bparseFromString\s*\(/, "DOMParser.parseFromString"},
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # A random-access `Char` view over ASCII bytes, used instead of `String#chars` on the
        # (overwhelmingly common) all-ASCII script. `chars` builds an `Array(Char)` sized to the
        # script — for a 256 KiB minified bundle that is a ~1 MiB heap allocation, and both strip
        # and strip_comments used to build their own, on every HTML/JS flow, on the fiber the
        # passive scan shares with the proxy.
        #
        # This is a struct wrapping a borrowed slice, so it allocates nothing. For ASCII the two
        # are isomorphic: byte index == char index and `unsafe_chr` on a byte < 0x80 is exactly
        # the Char `chars` would have held, so the lexers below produce byte-identical output.
        # A script with any non-ASCII byte still takes the `chars` path, which keeps this file's
        # char-offset-preserving invariant exactly as documented (blanking a multi-byte char to a
        # single space) rather than trading it for a byte-offset one.
        private struct AsciiChars
          def initialize(@bytes : Bytes)
          end

          def size : Int32
            @bytes.size
          end

          def [](index : Int32) : Char
            @bytes[index].unsafe_chr
          end
        end

        # Executable JS fragments in a response body, RAW (not yet stripped). `html`/`js` come
        # from the Context content-type gates.
        def self.scripts(text : String?, html : Bool, js : Bool) : Array(String)
          return [] of String if text.nil? || text.empty?
          out = [] of String
          each_script(text, html, js) { |body, _| out << body }
          out
        end

        # `scripts`, one fragment at a time with the BYTE offset it starts at in `text` (0 for a
        # JS response, which is one fragment). The passive JS reference scan (#1243) records
        # where in the response a literal sat, which `scripts`' bare strings cannot say; the two
        # share this walk so they cannot disagree about which blocks are code.
        def self.each_script(text : String, html : Bool, js : Bool, & : String, Int32 ->) : Nil
          return if text.empty?
          if js
            yield text, 0
          elsif html
            text.scan(JsScan.script_block) do |m|
              attrs = m[1]
              body = m[2]
              next if body.empty?
              next if JsScan.has_src.matches?(attrs)     # external script; body is decorative
              next if JsScan.non_js_type.matches?(attrs) # data/template island, not code
              yield body, m.byte_begin(2)
            end
          end
        end

        # The two output sides of one lex pass, so the lexers below never spell a nil test.
        # A nil side is one this call is not building (`strip` builds only `code`,
        # `strip_comments` only `kept`); `strip_both` builds both.
        #
        # Each side starts as a COPY of the source (for a non-ASCII script, as no marks over
        # it), and the lexers can only blank one position in it: `blank` on both sides,
        # `blank_code` on the code side alone. So "every offset in either view is the source's
        # offset", the invariant this file rests on, is the shape rather than an argument, and a
        # code char costs nothing at all. Writing every char into
        # two `String::Builder`s instead was most of the lex on a 1 MiB bundle. `T` is the
        # buffer `lex` picked: `Bytes` for an all-ASCII script, else a `BitArray` of blanked
        # positions over its `Array(Char)`.
        private struct Sink(T)
          getter code : T?
          getter kept : T?

          def initialize(@code : T?, @kept : T?)
          end

          def blank(i : Int32) : Nil
            blank_code(i)
            @kept.try { |side| space(side, i) }
          end

          def blank_code(i : Int32) : Nil
            @code.try { |side| space(side, i) }
          end

          private def space(side : Bytes, i : Int32) : Nil
            side[i] = 0x20_u8
          end

          private def space(side : BitArray, i : Int32) : Nil
            side[i] = true
          end
        end

        # Blank // line comments, /* */ block comments, and '…' / "…" / `…` string literals,
        # replacing their CONTENTS with spaces so byte/char offsets are preserved. A single
        # conservative left-to-right pass. Regex literals are consumed as one token but kept
        # verbatim (see `lex_regex`): a `"` or `//` inside one must not open a string or a
        # comment. Every consumed char emits exactly one char, so indices stay aligned.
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
        # bundle in bench/probe_passive_bench, 1.75ms → 1.47ms, and on its non-ASCII variant,
        # where `lex` falls back to `String#chars`, 2.92ms → 2.05ms, with one ~1 MiB
        # `Array(Char)` built instead of two. (Both before `Sink` stopped copying char by char.)
        #
        # Not a third lexer: `lex` below is the only one, and `strip`/`strip_comments` are it
        # with the other side's builder left nil. Keeping one walk is the point — a copy of this
        # control flow that drifted would desync the two views' offsets, which is the exact
        # failure `lex_string` is written the way it is to prevent.
        def self.strip_both(js : String) : {String, String}
          return {js, js} if js.empty?
          lex(js, code: true, kept: true)
        end

        # Opens a string / template literal. One home so the three places that ask — the top-level
        # dispatch, a nested literal inside a `${…}`, and the closing-delimiter test — cannot
        # drift apart on which quotes count.
        private def self.quote?(ch : Char) : Bool
          ch == '\'' || ch == '"' || ch == '`'
        end

        # The single left-to-right lexer behind all three entry points above, building the
        # sides asked for ("" for a side it was not asked for).
        private def self.lex(js : String, *, code : Bool, kept : Bool) : {String, String}
          if js.ascii_only?
            src = js.to_slice
            kept_s = ""
            code_s = ascii_copy(src, code) do |code_buf|
              kept_s = ascii_copy(src, kept) do |kept_buf|
                lex(AsciiChars.new(src), src.size, Sink(Bytes).new(code_buf, kept_buf))
              end
            end
            {code_s, kept_s}
          else
            chars = js.chars
            sink = Sink(BitArray).new(code ? BitArray.new(chars.size) : nil, kept ? BitArray.new(chars.size) : nil)
            lex(chars, chars.size, sink)
            {sink.code.try { |c| chars_to_s(chars, c, js.bytesize) } || "",
             sink.kept.try { |c| chars_to_s(chars, c, js.bytesize) } || ""}
          end
        end

        # A copy of the ASCII `src` that the block blanks in place, as the String it becomes (or
        # "" and a nil side when `want` is false). The lexer writes straight into the String's
        # own buffer: a `Bytes` side then `String.new(bytes)` copied every script twice per view,
        # 1 MiB per 256 KiB bundle for the pair (bench/probe_passive_bench, `JS bundle flow`).
        # Blanking writes only spaces, so the result is still ASCII and its length is its size.
        private def self.ascii_copy(src : Bytes, want : Bool, & : Bytes? -> Nil) : String
          unless want
            yield nil
            return ""
          end
          String.new(src.size) do |buf|
            buf.copy_from(src.to_unsafe, src.size)
            yield Bytes.new(buf, src.size)
            {src.size, src.size}
          end
        end

        # `chars` with every position `blanked` marks written as a space. A non-ASCII side is a
        # bit per char rather than its own `Array(Char)` copy: 4 bytes per char per view was
        # 2 MiB of the 4 MiB a 256 KiB non-ASCII bundle cost (bench/probe_passive_bench).
        private def self.chars_to_s(chars : Array(Char), blanked : BitArray, capacity : Int32) : String
          String.build(capacity) do |io|
            chars.each_with_index { |ch, i| io << (blanked.unsafe_fetch(i) ? ' ' : ch) }
          end
        end

        # Over `chars`, an AsciiChars view of an all-ASCII script (byte index == char index), else
        # its `Array(Char)`; both have the same `size`/`[]` shape, so this is compiled for each.
        private def self.lex(chars, n : Int32, out_to) : Nil
          i = 0
          last = -1 # index of the last non-space CODE char, for `regex_start?`
          while i < n
            # The token dispatch is spelled out here rather than delegated to a nilable-result
            # helper: the OVERWHELMINGLY common case is an ordinary code character, and deciding
            # it from the char in the loop keeps this hot path on a plain Int32. The branch
            # order (comment, then string, then regex) is what both projections use.
            c = chars[i]
            if c == '/' && i + 1 < n && chars[i + 1] == '/'
              i = blank_line_comment(chars, i, n, out_to)
            elsif c == '/' && i + 1 < n && chars[i + 1] == '*'
              i = blank_block_comment(chars, i, n, out_to)
            elsif quote?(c)
              i = lex_string(chars, i, n, out_to, 0)
              last = i - 1 # a literal ends an operand: its closing delimiter makes a `/` division
            elsif c == '/' && regex_start?(chars, last)
              i = lex_regex(chars, i, n)
              last = i - 1
            else
              last = i unless c.ascii_whitespace?
              i += 1
            end
          end
        end

        # Code chars after which a `/` starts a regex literal rather than a division. A `)` or `]`
        # is not here (`(a)/b`, `x[0]/2`), and neither is an identifier other than REGEX_KEYWORDS:
        # the usual heuristic, wrong on shapes like `if (x) /re/.test(y)`. Nor are `<` and `>`:
        # raw JSX's `</div>` and `<b>/path</b>` are far commoner than `a < /re/`.
        REGEX_AFTER = "(,=:[!&|?{};+-*%~^"

        # Keywords after which a `/` opens a regex (`return/^a/.test(e)`, minified).
        REGEX_KEYWORDS = %w[return typeof case delete void in of new throw yield await]

        # Can a `/` start a regex here? `last` is the index of the last non-space code char (-1
        # at the start of the fragment).
        private def self.regex_start?(chars, last : Int32) : Bool
          return true if last < 0
          p = chars[last]
          if p == '+' || p == '-'
            # `a++ / b`: a postfix ++/-- ends an operand.
            !(last > 0 && chars[last - 1] == p)
          elsif REGEX_AFTER.includes?(p)
            true
          elsif ident_char?(p)
            start = last
            while start > 0 && ident_char?(chars[start - 1])
              start -= 1
            end
            len = last - start + 1
            REGEX_KEYWORDS.any? do |kw|
              kw.bytesize == len && (0...len).all? { |k| chars[start + k] == kw.byte_at(k).unsafe_chr }
            end
          else
            false
          end
        end

        private def self.ident_char?(ch : Char) : Bool
          ch.ascii_alphanumeric? || ch == '_' || ch == '$'
        end

        # Consume a regex literal: through its closing `/`, honoring `\` escapes and `[…]`
        # classes (a `/` inside a class does not close it), or up to a newline if unterminated.
        # Emitted verbatim on both sides — a regex body is code, not string content — so neither
        # view's offsets move. The flags after it are ordinary identifier chars.
        private def self.lex_regex(chars, i : Int32, n : Int32) : Int32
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

        # Blank every remaining char of the fragment (one space each, offsets preserved) and
        # return the end index, so the caller's `while i < n` loop terminates immediately. Both
        # projections blank here — past the depth cap neither view is trustworthy.
        private def self.blank_rest(chars, i : Int32, n : Int32, out_to) : Int32
          while i < n
            out_to.blank(i)
            i += 1
          end
          n
        end

        # If chars[i] starts a // or /* */ comment, blank it (→ spaces, offsets preserved) and
        # return the index just past it; else nil. A comment is blanked in BOTH projections —
        # that is the one thing they agree on — and never recurses, so there is no `depth`.
        private def self.lex_comment_at(chars, i : Int32, n : Int32, out_to) : Int32?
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
        private def self.lex_string(chars, i : Int32, n : Int32, out_to, depth : Int32) : Int32
          quote = chars[i]
          i += 1 # opening delimiter kept on both sides
          while i < n
            ch = chars[i]
            if ch == '\\' && i + 1 < n
              out_to.blank_code(i) # escaped pair: blanked as two spaces, kept verbatim
              out_to.blank_code(i + 1)
              i += 2
            elsif quote == '`' && ch == '$' && i + 1 < n && chars[i + 1] == '{'
              i = lex_interpolation(chars, i, n, out_to, depth)
            elsif ch == quote
              i += 1 # closing delimiter kept on both sides
              break
            else
              out_to.blank_code(i) # content blanked (incl. newlines inside a template), or kept
              i += 1
            end
          end
          i
        end

        # Consume a template-literal `${…}` interpolation, tracking brace depth to find the
        # matching `}`. Its expression is CODE, so both projections keep it visible — the `code`
        # side so a source/sink keyword inside it survives (otherwise `innerHTML = `${location
        # .hash}`` loses its source and DOM-XSS misses it), the `kept` side because it was never
        # string content. They differ only on the delimiters: `code` blanks the `${` and the
        # matching `}` so source_in_window's /[;{}\n]/ statement-boundary scan does not truncate
        # the window at the interpolation, while `kept` copies them. Nested strings and comments
        # recurse through lex_string / lex_comment_at, so each side gets its own treatment there
        # too. `i` points at `$`.
        private def self.lex_interpolation(chars, i : Int32, n : Int32, out_to, depth : Int32) : Int32
          return blank_rest(chars, i, n, out_to) if depth >= MAX_INTERP_DEPTH
          out_to.blank_code(i) # blank the '${' delimiter on the code side (offset-preserved)
          out_to.blank_code(i + 1)
          i += 2
          braces = 1
          last = i - 1 # the `{`: a `/` right after it opens a regex
          while i < n && braces > 0
            ch = chars[i]
            if ch == '{' || ch == '}'
              braces += ch == '{' ? 1 : -1
              out_to.blank_code(i) if ch == '}' && braces == 0 # blank the OUTER closing '}'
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

        # If chars[i] starts a string, a template or a regex literal inside an interpolation, consume
        # it and return the index past it; else nil. The regex is what `${s.replace(/"/g,"&quot;")}`
        # needs: read as code, its `"` opened a string and blanked the rest of the script (Vue's
        # production build has one).
        private def self.lex_literal_at(chars, i : Int32, n : Int32, out_to, depth : Int32, last : Int32) : Int32?
          if quote?(chars[i])
            lex_string(chars, i, n, out_to, depth + 1)
          elsif chars[i] == '/' && regex_start?(chars, last)
            lex_regex(chars, i, n)
          end
        end

        # Blank a // comment through end-of-line (the terminating newline is left to the caller).
        private def self.blank_line_comment(chars, i : Int32, n : Int32, out_to) : Int32
          out_to.blank(i)
          out_to.blank(i + 1)
          i += 2
          while i < n && chars[i] != '\n'
            out_to.blank(i)
            i += 1
          end
          i
        end

        # Blank a /* … */ comment, delimiters included.
        private def self.blank_block_comment(chars, i : Int32, n : Int32, out_to) : Int32
          out_to.blank(i)
          out_to.blank(i + 1)
          i += 2
          while i < n && !(chars[i] == '*' && i + 1 < n && chars[i + 1] == '/')
            out_to.blank(i)
            i += 1
          end
          if i < n
            out_to.blank(i)
            out_to.blank(i + 1)
            i += 2
          end
          i
        end

        # DOM-XSS suspects in one STRIPPED script: {source label, sink label} for every sink
        # occurrence that has a taint source in the same statement (bounded by ;{} / newline
        # within WINDOW chars each side). Empty when no sink co-occurs with a source.
        def self.source_sink_pairs(code : String, sources = source_spans(code)) : Array({String, String})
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
          # allocation-free binary search (see `source_in_window`).
          return pairs if sources.empty?
          JsScan.sinks.each do |(sink_re, sink_label)|
            # `scan`, NOT a `while m = sink_re.match(code, pos)` loop: re-entering `match` with a
            # start offset is ~515× slower than one `scan` walk for the SAME matches and the SAME
            # allocation (74.00ms vs 143.64µs over 2448 hits in a 256 KiB body — pure CPU inside
            # the match call; `match_at_byte_index` is just as slow, so it is not char↔byte
            # conversion). `scan` yields the same MatchData, so begin/end are unchanged.
            navigates = sink_label.in?(NAV_ASSIGN, NAV_CALL, NAV_OPEN)
            code.scan(sink_re) do |m|
              from, to = m.byte_begin(0), m.byte_end(0)
              src = if navigates
                      navigation_source(code, sources, from, to) if navigates?(code.to_slice, from, sink_label, m[0])
                    else
                      markup_source(code, sources, from, to, sink_label)
                    end
              pairs << {src, sink_label} if src
            end
          end
          pairs
        end

        # Appended to a source's label when every occurrence in the statement is wrapped in
        # `encodeURIComponent(…)`.
        ENCODED = " (URI-encoded)"

        # Sinks that run their argument as code. `encodeURIComponent` leaves `'()*` alone, enough to
        # leave a single-quoted string and call something, so it is no defence there.
        CODE_SINKS = {"eval", "Function", "setTimeout/setInterval"}

        # The source an HTML or code sink's statement holds, marked when it is only there encoded.
        private def self.markup_source(code : String, sources : SourceIndex, from : Int32, to : Int32, sink : String) : String?
          src = source_in_window(code, sources, from, to) || return nil
          return src if CODE_SINKS.includes?(sink)
          lo, hi = statement_bounds(code.to_slice, from, to)
          bytes = code.to_slice
          before, after = calls_in(bytes, lo, from), calls_in(bytes, to, hi)
          return src if before.none?(&.encoder) && after.none?(&.encoder)
          sources.each do |(spans, label)|
            each_span_in(spans, lo, from) { |b, _| return label unless encoded_by?(before, b) }
            each_span_in(spans, to, hi) { |b, _| return label unless encoded_by?(after, b) }
          end
          "#{src}#{ENCODED}"
        end

        # The source that can choose where a navigation sink's statement goes, or nil. Sending the
        # page to its own URL (`location.href = location.href.split("?")[0]`), carrying the query
        # along whole (`"/login" + location.search`) and an `encodeURIComponent(…)` value all stay
        # on a URL the app wrote. A value taken OUT of the URL (`.slice(1)`, `.split("next=")[1]`)
        # or handed to a call (`new URL(location.href).searchParams.get(…)`) does not.
        private def self.navigation_source(code : String, sources : SourceIndex, from : Int32, to : Int32) : String?
          bytes = code.to_slice
          lo, hi = statement_bounds(bytes, from, to)
          before, after = calls_in(bytes, lo, from), calls_in(bytes, to, hi)
          sources.each do |(spans, label)|
            each_span_in(spans, lo, from) { |b, e| return label if steers?(bytes, before, label, b, e, from) }
            each_span_in(spans, to, hi) { |b, e| return label if steers?(bytes, after, label, b, e, hi) }
          end
          nil
        end

        # What takes an attacker-chosen part out of a whole URL. Not `.split(…)[0]`, nor the
        # `.substring(location.protocol.length)` of an http→https redirect.
        class_getter url_part : Regex { Utf8.tolerant(/\A\s*\.(?:split\s*\([^)]*\)\s*(?:\[\s*(?!0\s*\])|\.(?:pop|slice|at)\b)|match\s*\(|(?:slice|substr|substring)\s*\(\s*(?!0\s*,|[\w.$]*\bprotocol\.length))/) }

        URL_PART_WINDOW = 120

        # Can the source at [b, e), in a side of the statement that ends at `hi` and holds `calls`,
        # decide where a navigation goes?
        private def self.steers?(bytes : Bytes, calls : Array(Call), label : String, b : Int32, e : Int32, hi : Int32) : Bool
          return false if encoded_by?(calls, b)
          whole_url = WHOLE_URL.includes?(label)
          return true unless whole_url || label.in?("location.search", "location.hash")
          return true if calls.any?(&.holds?(b))
          k = skip_space(bytes, e, hi)
          return false unless k < hi && (bytes[k] == '.'.ord || bytes[k] == '['.ord)
          # A short copy, not a match at an offset: PCRE re-validates the whole script per call.
          !whole_url || JsScan.url_part.matches?(Utf8.text(bytes[k, {hi - k, URL_PART_WINDOW}.min]))
        end

        CONTROL_WORDS = {"if", "while", "for", "switch", "return"}.map(&.to_slice)

        # A call's parentheses, as the byte offsets of `(` and `)`.
        private record Call, open : Int32, close : Int32, encoder : Bool do
          def holds?(pos : Int32) : Bool
            open < pos < close
          end
        end

        # The calls in [lo, hi), one never closed there running to `hi`. A condition
        # (`if(location.hash)location.href=…`) and a plain group are not calls. One pass for the
        # whole side: walking back from each source instead made a script that is one long
        # comma-joined statement 16x slower.
        private def self.calls_in(bytes : Bytes, lo : Int32, hi : Int32) : Array(Call)
          calls = [] of Call
          opened = [] of {Int32, Bool?}
          (lo...hi).each do |i|
            case bytes[i]
            when '('.ord then opened << {i, encoder_call?(bytes, lo, i)}
            when ')'.ord then close_call(calls, opened.pop?, i)
            end
          end
          opened.each { |entry| close_call(calls, entry, hi) }
          calls
        end

        private def self.close_call(calls : Array(Call), entry : {Int32, Bool?}?, at : Int32) : Nil
          return unless entry
          encoder = entry[1]
          calls << Call.new(entry[0], at, encoder) unless encoder.nil?
        end

        # Whether the `(` at `pos` calls `encodeURIComponent`, or nil when it is no call.
        private def self.encoder_call?(bytes : Bytes, lo : Int32, pos : Int32) : Bool?
          return true if word_before?(bytes, lo, pos, ENCODER)
          return nil unless pos > lo && (bytes[pos - 1].unsafe_chr.ascii_alphanumeric? || bytes[pos - 1].in?(0x5F_u8, 0x24_u8))
          CONTROL_WORDS.any? { |word| word_before?(bytes, lo, pos, word) } ? nil : false
        end

        private def self.encoded_by?(calls : Array(Call), pos : Int32) : Bool
          calls.any? { |call| call.encoder && call.holds?(pos) }
        end

        DECLARATIONS = {"const", "let", "var"}.map(&.to_slice)
        WINDOW_NAMES = {"window", "document", "self", "top", "parent", "globalThis", "opener", "contentWindow"}.map(&.to_slice)

        # Is the `location` at `from` the browser's? A variable of that name is not, nor is a
        # property of some other object (`this.location = H.fromUrl(location.href)`, a router).
        # `x.location.href =` and `.replace(` keep any receiver but `this`: only the bare
        # assignment is a shape an ordinary object shares.
        private def self.navigates?(bytes : Bytes, from : Int32, sink : String, text : String) : Bool
          return true if sink == NAV_OPEN || text.starts_with?("window")
          floor = {from - WINDOW, 0}.max
          if from > floor && bytes[from - 1] == '.'.ord
            return true if from - 1 > floor && bytes[from - 2] == ']'.ord # `frames[0].location`
            return !word_before?(bytes, floor, from - 1, "this".to_slice) if sink == NAV_CALL || text.includes?(".href")
            return WINDOW_NAMES.any? { |name| word_before?(bytes, floor, from - 1, name) }
          end
          DECLARATIONS.none? { |word| word_before?(bytes, floor, from, word) }
        end

        # Request-building sinks for client-side path traversal (CSPT): a taint source in the URL
        # argument re-points a same-origin request with the victim's credentials. Kept apart from
        # SINKS because DomXss labels everything it pairs as XSS. The third field is which
        # top-level argument holds the URL (XHR's `open(method, url)` is the one at index 1), and
        # `window.open` is excluded from `.open(` — it is a navigation sink, and SINKS has it.
        class_getter request_sinks : Array({Regex, String, Int32}) do
          ([
            {/\bfetch\s*\(/, "fetch", 0},
            {/(?<!window)\.open\s*\(/, "XMLHttpRequest.open", 1},
            {/\baxios(?:\.(?:get|post|put|patch|delete|request))?\s*\(/, "axios", 0},
            {/(?:\$|\bjQuery)\.(?:ajax|get|post|getJSON)\s*\(/, "jQuery.ajax", 0},
            {/\bnew\s+Request\s*\(/, "Request", 0},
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
            {/\buseParams\s*\(/, "useParams()"},
            {/\$?\broute\.params\b/, "route.params"},
            {/\brouter\.query\b/, "router.query"},
            {/\bsearchParams\.get\s*\(/, "searchParams.get()"},
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # Sources that are the whole current URL. Re-requesting it (`fetch(location.href)`, a
        # PJAX refresh) goes nowhere the navigation did not already go; it takes an app-chosen
        # path around it (`+` or a template) to traverse.
        WHOLE_URL = Set{"location.href", "document.URL", "document.documentURI", "document.baseURI", "document.location"}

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
                                      kept : String? = nil) : Array({String, String})
          pairs = [] of {String, String}
          all = nil
          twin = kept.try { |k| Twin.new(code.to_slice, k.to_slice) }
          JsScan.request_sinks.each do |(sink_re, sink_label, arg)|
            next if arg == 1 && !JsScan.xhr.matches?(code)
            found = hits = 0
            # End of the last URL span read: a call nested in it was already read (keeps the walk
            # linear). Only the URL span: a call in a config's `success:` callback is its own request.
            past = 0
            code.scan(sink_re) do |m|
              next if m.byte_begin(0) < past
              break if (hits += 1) > MAX_SINK_HITS
              # Router sources are scanned on the first sink hit, so a script with no request
              # sink pays nothing for them, and one with no source at all returns here.
              all ||= sources.reject { |(_, label)| NOT_URL.includes?(label) || (!messages && label == MESSAGE_DATA) } +
                      router_spans(code)
              return pairs if all.empty?
              lo, hi = argument_span(code, m.byte_end(0), arg)
              lo, hi = config_url_span(code, lo, hi)
              past = hi if lo < hi
              next unless label = url_source(code, all, lo, path_end(code, twin, lo, hi))
              pair = {label, sink_label}
              next if pairs.includes?(pair)
              pairs << pair
              break if (found += 1) == all.size # every label already paired with this sink
            end
          end
          pairs
        end

        # The first source (in `all`'s order) used unencoded in the URL span [lo, hi), or nil.
        private def self.url_source(code : String, all : SourceIndex, lo : Int32, hi : Int32) : String?
          bytes = code.to_slice
          all.each do |(spans, label)|
            next if WHOLE_URL.includes?(label) && !composed?(bytes, lo, hi)
            return label if unencoded_within?(code, spans, lo, hi, label.in?("location.search", "location.hash"))
          end
          nil
        end

        # Where the path part of the URL span [lo, hi) ends: at the first `?` inside a string or
        # template literal (blank in `code`, kept in `kept`), or `hi`.
        private def self.path_end(code : String, twin : Twin?, lo : Int32, hi : Int32) : Int32
          return hi unless twin
          c = code.to_slice
          # A blank is ASCII, so it starts a char and `kept_at` lands on its twin exactly.
          (lo...hi).find { |i| c[i] == ' '.ord && twin.kept[twin.kept_at(i)]? == '?'.ord } || hi
        end

        # `code` and `kept` hold the same chars (one emitted per consumed char), but not the same
        # bytes: a multi-byte char inside a literal is ONE blank in `code`. This walks both in
        # step to find a `code` byte offset's twin in `kept`. Sink hits arrive in order, so the
        # cursor moves forward and a script costs one walk; an earlier offset restarts it.
        private class Twin
          getter kept : Bytes
          @c = 0
          @k = 0

          def initialize(@code : Bytes, @kept : Bytes)
          end

          def kept_at(off : Int32) : Int32
            return off if @code.size == @kept.size # no multi-byte literal char: same offsets
            @c = @k = 0 if off < @c
            while @c < off && @k < @kept.size
              @c += char_len(@code[@c])
              @k += char_len(@kept[@k])
            end
            @k
          end

          # Byte length of the UTF-8 sequence led by `b` (both sides are valid UTF-8).
          private def char_len(b : UInt8) : Int32
            b < 0xC0 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4
          end
        end

        # ROUTER_SOURCES occurrences in the same shape as `source_spans`, appended after it so a
        # SOURCES hit keeps its label.
        private def self.router_spans(code : String) : SourceIndex
          index = [] of {Array({Int32, Int32}), String}
          JsScan.router_sources.each do |(re, label)|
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
        private def self.config_url_span(code : String, lo : Int32, hi : Int32) : {Int32, Int32}
          bytes = code.to_slice
          i = skip_space(bytes, lo, hi)
          return {lo, hi} unless i < hi && bytes[i] == '{'.ord
          prop = i + 1
          while prop < hi
            _, e = argument_span(code, prop, 0)
            e = hi if e > hi
            k = skip_space(bytes, prop, e)
            if bytes[k, {URL_KEY.size, e - k}.min] == URL_KEY && (c = skip_space(bytes, k + URL_KEY.size, e)) < e && bytes[c] == ':'.ord
              return {c + 1, e}
            end
            break unless e < hi && bytes[e] == ','.ord
            prop = e + 1
          end
          {hi, hi}
        end

        URL_KEY = "url".to_slice

        private def self.skip_space(bytes : Bytes, i : Int32, hi : Int32) : Int32
          while i < hi && bytes[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          i
        end

        # Is `word` the identifier ending just before `pos` (whitespace skipped), not the tail of
        # a longer one? Bounded below by `lo`.
        private def self.word_before?(bytes : Bytes, lo : Int32, pos : Int32, word : Bytes) : Bool
          j = pos - 1
          while j >= lo && bytes[j].unsafe_chr.ascii_whitespace?
            j -= 1
          end
          start = j - word.size + 1
          return false unless start >= lo && bytes[start, word.size] == word
          start == lo || !(bytes[start - 1].unsafe_chr.ascii_alphanumeric? || bytes[start - 1] == '_'.ord || bytes[start - 1] == '$'.ord)
        end

        # Does [lo, hi) build a URL around something (a `+` or a template literal)?
        private def self.composed?(bytes : Bytes, lo : Int32, hi : Int32) : Bool
          (lo...hi).any? { |i| bytes[i] == '+'.ord || bytes[i] == '`'.ord }
        end

        # Does `spans` hold an occurrence inside [lo, hi) that no `encodeURIComponent(` call
        # around it covers? Walks outward from each candidate to its enclosing `(`s, within the
        # argument, and checks the identifier in front of each. With `query`, an occurrence
        # used whole is skipped too (see `whole_query?`).
        private def self.unencoded_within?(code : String, spans : Array({Int32, Int32}), lo : Int32, hi : Int32, query = false) : Bool
          return false unless first = spans.bsearch_index { |(b, _)| b >= lo }
          bytes = code.to_slice
          spans.each(within: first..) do |(b, e)|
            break if e > hi
            next if query && whole_query?(bytes, b, e, lo)
            return true unless encoded_at?(bytes, b, lo)
          end
          false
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

        ENCODER = "encodeURIComponent".to_slice

        private def self.encoded_at?(bytes : Bytes, pos : Int32, lo : Int32) : Bool
          depth = 0
          i = pos - 1
          while i >= lo
            case bytes[i]
            when ')'.ord then depth += 1
            when '('.ord
              if depth == 0
                return true if word_before?(bytes, lo, i, ENCODER)
              else
                depth -= 1
              end
            end
            i -= 1
          end
          false
        end

        # The bytes that end a statement, hence bound a source↔sink window: ';' '{' '}' '\n'.
        # Held as BYTES, and the window walk below is a direct byte scan outward from the sink —
        # NOT `String#rindex`/`index` over a substring. Two reasons: `String#rindex(Regex)` walks
        # the whole subject FORWARD keeping the last match and allocates a MatchData per boundary,
        # and taking the `pre`/`post` substrings at all is what made this quadratic on a non-ASCII
        # script. The scan stops at the first boundary in each direction, so it touches at most
        # WINDOW bytes per side and allocates nothing — and this runs once per sink occurrence.
        BOUNDS = {0x3Bu8, 0x7Bu8, 0x7Du8, 0x0Au8}

        # {byte spans, label} per source with an occurrence; see `source_spans`.
        alias SourceIndex = Array({Array({Int32, Int32}), String})

        # Every taint SOURCE occurrence in the script, as BYTE spans, in SOURCES order. Scanned
        # once per script — the index `source_in_window` binary-searches instead of re-running
        # the source patterns per sink occurrence. Fewer scans than there are SOURCES entries:
        # the ones sharing a literal prefix are found by the factored SOURCE_SCANS passes and
        # bucketed by capture (see SOURCE_SCANS), the rest by SOLO_SOURCES. Sources with no
        # occurrence are dropped, so a script carrying one source pays one entry, not thirteen;
        # an empty result is exactly the old `SOURCES.any?` prefilter's "no source anywhere"
        # verdict.
        #
        # `scan` yields NON-OVERLAPPING matches left to right, so within one entry both `begin` and
        # `end` are strictly increasing — the property `span_within?` binary-searches on.
        def self.source_spans(code : String) : SourceIndex
          # One bucket per SOURCES entry, filled by the factored scans below and then emitted in
          # SOURCES order. `scan` walks left to right and never overlaps, so appending in scan
          # order leaves every bucket ascending in both begin and end — the property
          # `span_within?` binary-searches on — and a bucket fed by several alternatives of one
          # factored regex (location.href / location.pathname) inherits it as a subsequence.
          buckets = Array(Array({Int32, Int32})).new(JsScan.sources.size) { [] of {Int32, Int32} }
          JsScan.source_scans.each do |(re, slot_of)|
            code.scan(re) do |m|
              next unless slot = slot_of[m[1]]?
              buckets[slot] << {m.byte_begin(0), m.byte_end(0)}
            end
          end
          JsScan.solo_sources.each do |slot|
            re = JsScan.sources[slot][0]
            code.scan(re) { |m| buckets[slot] << {m.byte_begin(0), m.byte_end(0)} }
          end
          index = [] of {Array({Int32, Int32}), String}
          buckets.each_with_index do |spans, slot|
            index << {spans, JsScan.sources[slot][1]} unless spans.empty?
          end
          index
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
              break
            end
            i -= 1
          end
          # Statement end: the FIRST boundary after the sink (else the window ceiling).
          hi = ceil
          j = to
          while j < ceil
            if BOUNDS.includes?(bytes[j])
              hi = j
              break
            end
            j += 1
          end
          {lo, hi}
        end

        # The first taint source inside the statement window around [from, to), or nil.
        # Offsets are BYTE offsets. Char-index slicing (`code[floor...from]`) is O(1) only while
        # the script is all-ASCII; one non-ASCII byte anywhere makes every `String#[]` walk from
        # the start, and this runs per sink occurrence — thousands of times in a minified bundle.
        # A single accented char in a regex literal (kept intact by `strip`, by design) is enough:
        # measured 9ms → 1765ms per flow, on the fiber the passive scan shares with the proxy.
        private def self.source_in_window(code : String, sources : SourceIndex,
                                          from : Int32, to : Int32) : String?
          lo, hi = statement_bounds(code.to_slice, from, to)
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
          sources.each do |(spans, label)|
            return label if span_within?(spans, lo, from) || span_within?(spans, to, hi)
          end
          nil
        end
      end
    end
  end
end
