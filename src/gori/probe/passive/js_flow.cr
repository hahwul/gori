module Gori
  module Probe
    module Passive
      # Does the VALUE of a taint source reach the sink it shares a statement with? Being in one
      # statement is not enough: a source is just as often tested (`location.hash&&go()`), written
      # (`location.hash="#2",el.innerHTML="2"`), measured, or made harmless on its way
      # (`parseInt(location.hash.slice(1))`). Everything here reads STRIPPED code (`strip`).
      module JsScan
        # What the value is for. A cleaning call that serves one does nothing for another.
        private enum Use
          Markup
          Code
          Navigation
          Request
        end

        private enum Reach
          No
          Encoded
          Yes
        end

        # Appended to a source's label when every occurrence in the statement is wrapped in
        # `encodeURIComponent(…)`.
        ENCODED = " (URI-encoded)"

        NAV_SINKS = {NAV_ASSIGN, NAV_CALL, NAV_OPEN}

        # Sinks that run their argument as code. `encodeURIComponent` leaves `'()*` alone, enough to
        # leave a single-quoted string and call something, so it is no defence there.
        CODE_SINKS = {"eval", "Function", TIMER}

        # Sinks that use every argument. The others use the first alone
        # (`setTimeout(restore, 300, location.pathname)`).
        EVERY_ARGUMENT = {"insertAdjacentHTML", "document.write", "Function"}

        # The first source, in SOURCES order, whose value reaches the sink matched at [from, to).
        private def self.source_reaching(code : String, twin : Twin?, sources : SourceIndex,
                                         from : Int32, to : Int32, sink : String) : String?
          bytes = code.to_slice
          lo, hi = statement_bounds(bytes, from, to)
          return nil unless source_within?(sources, lo, from, to, hi)
          hi = value_end(bytes, to, hi, EVERY_ARGUMENT.includes?(sink))
          use = sink_use(sink)
          return nil if use.navigation? && twin && JsScan.own_host.matches?(twin.text_at(to, OWN_HOST_WINDOW))
          return nil if sink == TIMER && function?(bytes, to, hi)
          before, after = calls_in(bytes, lo, from), calls_in(bytes, to, hi)
          encoded = nil
          sources.each do |(spans, label)|
            each_span_in(spans, lo, from) do |b, e|
              next unless hands_on?(bytes, before, lo, b, e, from, hi)
              reach = reach(bytes, before, use, label, lo, b, e, from)
              return label if reach.yes?
              encoded ||= label if reach.encoded?
            end
            each_span_in(spans, to, hi) do |b, e|
              reach = reach(bytes, after, use, label, to, b, e, hi)
              return label if reach.yes?
              encoded ||= label if reach.encoded?
            end
          end
          encoded.try { |label| "#{label}#{ENCODED}" }
        end

        private def self.sink_use(sink : String) : Use
          return Use::Navigation if NAV_SINKS.includes?(sink)
          CODE_SINKS.includes?(sink) ? Use::Code : Use::Markup
        end

        # How the source at [b, e) arrives, in a side of the statement that spans [lo, hi) and
        # holds `calls`.
        private def self.reach(bytes : Bytes, calls : Array(Call), use : Use, label : String,
                               lo : Int32, b : Int32, e : Int32, hi : Int32) : Reach
          return Reach::No if judged?(bytes, calls, lo, b, e, hi)
          reach = cleaned(calls, use, b)
          return reach unless use.navigation? && reach.yes?
          steers?(bytes, calls, label, b, e, hi) ? reach : Reach::No
        end

        # What the calls around the source leave of it. Innermost first: `decodeURIComponent(
        # escape(…))` gives back what `escape` took.
        private def self.cleaned(calls : Array(Call), use : Use, b : Int32) : Reach
          reach = Reach::Yes
          calls.each do |call|
            next unless call.holds?(b)
            case call.kind
            when .number? then return Reach::No
            when .url?
              # `new URL("/me", location.href)`: only the base.
              return Reach::No if call.comma.try { |comma| b > comma }
            when .decoder? then reach = Reach::Yes
            when .markup?  then reach = Reach::No if use.markup?
            when .encoder? then reach = percent_encoded(reach, use)
            end
          end
          reach
        end

        private def self.percent_encoded(reach : Reach, use : Use) : Reach
          return Reach::No if use.navigation? || use.request?
          use.markup? && reach.yes? ? Reach::Encoded : reach
        end

        # What a navigation URL opens with when the app chose its host: a path, a query or a
        # relative file on its own, a whole origin, or a scheme that opens another program. Not a
        # lone `"/"`, which `/evil.test` turns into another host.
        class_getter own_host : Regex do
          Utf8.tolerant(%r{\A\s*["'`](?:/[^/\\"'`$\s]|[\w%~.\-]*[?#]|[\w%~.\-]+/|(?:https?:)?//[^/\\"'`$\s?#]+[/?#]|(?:mailto|tel|sms|whatsapp|tg):)})
        end

        OWN_HOST_WINDOW = 120

        # What takes an attacker-chosen part out of a whole URL. Not `.split(…)[0]`, nor the
        # `.substring(location.protocol.length)` of an http→https redirect.
        class_getter url_part : Regex { Utf8.tolerant(/\A\s*\.(?:split\s*\([^)]*\)\s*(?:\[\s*(?!0\s*\])|\.(?:pop|slice|at)\b)|match\s*\(|(?:slice|substr|substring)\s*\(\s*(?!0\s*,|[\w.$]*\bprotocol\.length))/) }

        URL_PART_WINDOW = 120

        # Can the source at [b, e) decide where a navigation goes? Sending the page to its own URL
        # (`location.href = location.href.split("?")[0]`) or carrying the query along whole
        # (`"/login" + location.search`) stays on a URL the app wrote. A value taken OUT of the URL
        # (`.slice(1)`, `.split("next=")[1]`) or handed to a call
        # (`new URL(location.href).searchParams.get(…)`) does not.
        private def self.steers?(bytes : Bytes, calls : Array(Call), label : String, b : Int32, e : Int32, hi : Int32) : Bool
          whole_url = WHOLE_URL.includes?(label)
          return true unless whole_url || label.in?("location.search", "location.hash")
          return true if calls.any? { |call| !call.kind.condition? && call.holds?(b) }
          k = skip_space(bytes, e, hi)
          return false unless k < hi && (bytes[k] == '.'.ord || bytes[k] == '['.ord)
          # A short copy, not a match at an offset: PCRE re-validates the whole script per call.
          !whole_url || JsScan.url_part.matches?(Utf8.text(bytes[k, {hi - k, URL_PART_WINDOW}.min]))
        end

        # The calls that matter by name. The HTML escapers are the names libraries and apps share
        # (`DOMPurify.sanitize`, `_.escape`, `escapeHtml`), and jQuery's `.text(…)`.
        private enum CallKind
          Plain
          Condition # `if (…)`: tested, not used
          Url       # `new URL(…, base)`
          Encoder
          Decoder
          Markup
          Number
        end

        CALL_KINDS = {
          "if" => CallKind::Condition, "while" => CallKind::Condition, "for" => CallKind::Condition,
          "switch" => CallKind::Condition, "URL" => CallKind::Url, "encodeURIComponent" => CallKind::Encoder,
          "decodeURIComponent" => CallKind::Decoder, "decodeURI" => CallKind::Decoder, "unescape" => CallKind::Decoder,
          "sanitize" => CallKind::Markup, "sanitizeHtml" => CallKind::Markup, "sanitizeHTML" => CallKind::Markup,
          "escape" => CallKind::Markup, "escapeHtml" => CallKind::Markup, "escapeHTML" => CallKind::Markup,
          "text" => CallKind::Markup, "parseInt" => CallKind::Number, "parseFloat" => CallKind::Number,
          "Number" => CallKind::Number,
        }.map { |name, kind| {name.to_slice, kind} }

        # A call's parentheses, as the byte offsets of `(`, of `)` and of the first `,` between its
        # arguments.
        private record Call, open : Int32, close : Int32, comma : Int32?, kind : CallKind do
          def holds?(pos : Int32) : Bool
            open < pos < close
          end
        end

        # The calls in [lo, hi), inner before outer, one never closed there running to `hi`. A
        # plain group is no call. One pass for the whole side: walking back from each source
        # instead made a script that is one long comma-joined statement 16x slower.
        private def self.calls_in(bytes : Bytes, lo : Int32, hi : Int32) : Array(Call)
          calls = [] of Call
          opened = [] of {Int32, Int32?}
          (lo...hi).each do |i|
            case bytes[i]
            when '('.ord, '['.ord then opened << {i, nil}
            when ')'.ord, ']'.ord then close_call(calls, bytes, lo, opened.pop?, i)
            when ','.ord
              if (last = opened.last?) && last[1].nil?
                opened[-1] = {last[0], i}
              end
            end
          end
          opened.reverse_each { |entry| close_call(calls, bytes, lo, entry, hi) }
          calls
        end

        private def self.close_call(calls : Array(Call), bytes : Bytes, lo : Int32, entry : {Int32, Int32?}?, at : Int32) : Nil
          return unless entry
          open, comma = entry
          return unless bytes[open] == '('.ord
          kind = call_kind(bytes, lo, open) || return
          calls << Call.new(open, at, comma, kind)
        end

        # What the `(` at `pos` calls, or nil when it only groups.
        private def self.call_kind(bytes : Bytes, lo : Int32, pos : Int32) : CallKind?
          stop = skip_space_back(bytes, pos, lo)
          return nil unless stop > lo
          return CallKind::Plain if bytes[stop - 1].in?(')'.ord, ']'.ord) # `f()(…)`, `t[0](…)`
          word = bytes[(start = word_start(bytes, stop, lo)), stop - start]
          return nil if word.empty? || word == RETURN
          CALL_KINDS.each { |(name, kind)| return kind if name == word }
          CallKind::Plain
        end

        RETURN = "return".to_slice

        # Methods that say something about a string and give none of it back.
        MEASURES = {"indexOf", "lastIndexOf", "includes", "startsWith", "endsWith", "search", "charCodeAt"}.map(&.to_slice)
        LENGTH   = "length".to_slice

        # Is the source at [b, e) only written, compared, measured or tested? Follows the value out
        # of the members and calls around it: `new URLSearchParams(location.search).get("a")==="1"`.
        private def self.judged?(bytes : Bytes, calls : Array(Call), lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          return true if compared_before?(bytes, lo, b)
          k = e
          loop do
            k, measured = member_end(bytes, k, hi)
            return true if measured || tested_at?(bytes, k, hi)
            return false unless k < hi && bytes[k] == ')'.ord
            return false unless calls.any? { |call| call.close == k && !call.kind.condition? }
            k += 1
          end
        end

        # `"#debug"===window.location.hash`
        private def self.compared_before?(bytes : Bytes, lo : Int32, b : Int32) : Bool
          i = skip_space_back(bytes, b, lo)
          while i > lo && bytes[i - 1] == '.'.ord
            i = skip_space_back(bytes, word_start(bytes, i - 1, lo), lo)
          end
          i - 2 >= lo && bytes[i - 1] == '='.ord && bytes[i - 2].in?('='.ord, '!'.ord)
        end

        # The end of the `.name`, `?.name`, `(…)` and `[…]` that follow a value at `k`, and whether
        # the last of them only measures it.
        private def self.member_end(bytes : Bytes, k : Int32, hi : Int32) : {Int32, Bool}
          measured = false
          while (i = skip_space(bytes, k, hi)) < hi
            i += 1 if bytes[i] == '?'.ord && i + 1 < hi && bytes[i + 1] == '.'.ord
            case bytes[i]
            when '.'.ord
              start = skip_space(bytes, i + 1, hi)
              k = word_end(bytes, start, hi)
              called = (paren = skip_space(bytes, k, hi)) < hi && bytes[paren] == '('.ord
              name = bytes[start, k - start]
              measured = called ? MEASURES.includes?(name) : name == LENGTH
            when '('.ord then k = close_of(bytes, i, hi)
            when '['.ord
              k = close_of(bytes, i, hi)
              measured = false
            else return {i, measured}
            end
          end
          {hi, measured}
        end

        # Just past the bracket that closes the one at `i`, or `hi`.
        private def self.close_of(bytes : Bytes, i : Int32, hi : Int32) : Int32
          depth = 0
          (i...hi).each do |k|
            case bytes[k]
            when '('.ord, '['.ord then depth += 1
            when ')'.ord, ']'.ord then return k + 1 if (depth -= 1) == 0
            end
          end
          hi
        end

        # Does the operator at `k` write or test what stands before it? `=>` does neither, nor do
        # `?.`, `??` and `||`, which hand the value on.
        private def self.tested_at?(bytes : Bytes, k : Int32, hi : Int32) : Bool
          return false unless k < hi
          after = k + 1 < hi ? bytes[k + 1].unsafe_chr : ' '
          case bytes[k].unsafe_chr
          when '='      then after != '>'
          when '!', '+' then after == '='
          when '<', '>' then true
          when '&'      then after == '&'
          when '?'      then after != '.' && after != '?'
          else               false
          end
        end

        # A source in front of the sink. Next to it (`$(location.hash).html(x)`) it counts. Behind a
        # `,`, a condition or a `?` it is another expression, whose value goes on only through a
        # name: `e=location.hash.slice(1),el.innerHTML=e`.
        private def self.hands_on?(bytes : Bytes, calls : Array(Call), lo : Int32, b : Int32, e : Int32, from : Int32, hi : Int32) : Bool
          tested = calls.any? { |call| call.kind.condition? && call.holds?(b) }
          return true unless tested || separated?(bytes, e, from)
          name = assigned_name(bytes, calls, lo, b)
          !name.nil? && word_in?(bytes, name, e, hi)
        end

        private def self.separated?(bytes : Bytes, e : Int32, from : Int32) : Bool
          depth = 0
          (e...from).each do |i|
            case bytes[i]
            when '('.ord, '['.ord then depth += 1
            when ')'.ord, ']'.ord then depth -= 1 if depth > 0
            when ','.ord          then return true if depth == 0
            when '&'.ord, '|'.ord then return true if depth == 0 && bytes[i + 1] == bytes[i]
            when '?'.ord          then return true if depth == 0 && bytes[i + 1] != '.'.ord
            end
          end
          false
        end

        # The name the expression around the source at `b` is assigned to, or nil.
        private def self.assigned_name(bytes : Bytes, calls : Array(Call), lo : Int32, b : Int32) : Bytes?
          i = b - 1
          while i > lo
            case bytes[i]
            when ','.ord
              return nil if calls.none? { |call| call.open < i && call.holds?(b) }
            when '='.ord
              return nil if bytes[i + 1].in?('='.ord, '>'.ord) || bytes[i - 1].in?('='.ord, '!'.ord, '<'.ord, '>'.ord)
              stop = skip_space_back(bytes, i, lo)
              start = word_start(bytes, stop, lo)
              return start < stop ? bytes[start, stop - start] : nil
            end
            i -= 1
          end
          nil
        end

        # Is `name` a whole word somewhere in [lo, hi)?
        private def self.word_in?(bytes : Bytes, name : Bytes, lo : Int32, hi : Int32) : Bool
          i = lo
          while i < hi
            if ident_char?(bytes[i].unsafe_chr)
              stop = word_end(bytes, i, hi)
              return true if bytes[i, stop - i] == name
              i = stop
            else
              i += 1
            end
          end
          false
        end

        # Where the value a sink takes at `to` ends: the `)` of its call, or the `,` after it.
        private def self.value_end(bytes : Bytes, to : Int32, hi : Int32, every_argument : Bool) : Int32
          depth = 0
          (to...hi).each do |i|
            case bytes[i]
            when '('.ord, '['.ord then depth += 1
            when ')'.ord, ']'.ord
              return i if depth == 0
              depth -= 1
            when ','.ord then return i if depth == 0 && !every_argument
            end
          end
          hi
        end

        # A timer given a function runs that, not a string.
        private def self.function?(bytes : Bytes, to : Int32, hi : Int32) : Bool
          i = skip_space(bytes, to, hi)
          return true if bytes[i, {FUNCTION.size, hi - i}.min] == FUNCTION
          (i...hi - 1).any? { |k| bytes[k] == '='.ord && bytes[k + 1] == '>'.ord }
        end

        FUNCTION = "function".to_slice

        private def self.skip_space(bytes : Bytes, i : Int32, hi : Int32) : Int32
          while i < hi && bytes[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          i
        end

        # Just past the last non-space byte before `i`, or `lo`.
        private def self.skip_space_back(bytes : Bytes, i : Int32, lo : Int32) : Int32
          while i > lo && bytes[i - 1].unsafe_chr.ascii_whitespace?
            i -= 1
          end
          i
        end

        # Where the identifier that ends at `stop` starts; `stop` when there is none.
        private def self.word_start(bytes : Bytes, stop : Int32, lo : Int32) : Int32
          while stop > lo && ident_char?(bytes[stop - 1].unsafe_chr)
            stop -= 1
          end
          stop
        end

        private def self.word_end(bytes : Bytes, i : Int32, hi : Int32) : Int32
          while i < hi && ident_char?(bytes[i].unsafe_chr)
            i += 1
          end
          i
        end

        # Is `word` the identifier ending just before `pos` (whitespace skipped), not the tail of
        # a longer one? Bounded below by `lo`.
        private def self.word_before?(bytes : Bytes, lo : Int32, pos : Int32, word : Bytes) : Bool
          stop = skip_space_back(bytes, pos, lo)
          start = word_start(bytes, stop, lo)
          bytes[start, stop - start] == word
        end
      end
    end
  end
end
