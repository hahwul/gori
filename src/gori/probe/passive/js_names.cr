require "./js_scan"
require "./js_flow"

module Gori
  module Probe
    module Passive
      # Follows what a script takes out of the page's URL through the variables it keeps it in:
      #
      #   const params = new URLSearchParams(location.search);
      #   const next = params.get("next");
      #   if (next) location.href = next;
      #
      # Every place that reads such a variable becomes one more occurrence of the source, and the sink in
      # its statement judges it as it would the source itself. Only what surely gives the value on is
      # followed, and only up to the first place that looks at the value (`if (next.startsWith("/"))`,
      # `allowed.includes(next)`): what comes behind a check is the script's own answer to it. Everything
      # here reads STRIPPED code.
      module JsScan
        # What a variable holds.
        private enum Held
          Whole # as the browser gives it, `location.hash`
          Part  # what the visitor chose, `location.hash.slice(1)`
          Path  # a path of the script's own that ends in a part, `"/api/users/"+id`
          Mixed # any other text with some of it in the middle, `"<b>"+q+"</b>"`
          Query # `new URLSearchParams(location.search)`
          Link  # `new URL(location.href)`
          Table # its parameters as an object, `Object.fromEntries(new URLSearchParams(location.search))`
        end

        # What is held of the source `label`.
        private record Value, held : Held, label : String do
          def piece : Value
            copy_with(held: Held::Part)
          end

          # Is it the text itself, and not what asks for one?
          def text? : Bool
            held.whole? || held.part? || held.path? || held.mixed?
          end

          # The label of a place that reads it.
          def tag : String
            case held
            when .part?  then "#{label}#{TAKEN}"
            when .path?  then "#{label}#{BUILT}"
            when .mixed? then "#{label}#{MIXED}"
            else              label
            end
          end
        end

        # A value at [b, e).
        private record Trace, b : Int32, e : Int32, value : Value

        # The sources a link sets. The path is not one: a browser escapes it, and most scripts only look
        # for the page they are on there.
        FOLLOWED = {"location.hash", "location.search", "location.href", "document.URL", "document.documentURI", "document.location", ANSWERED}

        # Behind the label of a value that is taken out of its source already, for `steers?`.
        TAKEN = " value"
        # And of a path that one was put into, and of any other text.
        BUILT = " path"
        MIXED = " text"

        # The source that a place with this label reads.
        def self.source_name(label : String) : String
          {TAKEN, BUILT, MIXED}.reduce(label) { |name, mark| name.sub(mark, "") }
        end

        # How often one variable is read, and how far behind it.
        MAX_USES  =     16
        NAME_SPAN =  4_000
        CALL_SPAN = 16_000

        # `sources` with the places that read a variable a source was kept in. `kept` is the script with its
        # strings, and `budget` what is left for the scripts of the page.
        def self.with_names(code : String, kept : String, sources : SourceIndex, budget : Budget = Budget.new) : SourceIndex
          return sources unless sources.any? { |(_, label)| FOLLOWED.includes?(label) }
          bytes = code.to_slice
          twin = Twin.new(bytes, kept.to_slice)
          found = {} of String => Array({Int32, Int32})
          sources.each do |(spans, label)|
            next unless FOLLOWED.includes?(label)
            spans.each do |(b, e)|
              break if budget.spent?
              next if word_before?(bytes, b, e, PATHNAME)
              held = label == ANSWERED ? Value.new(Held::Part, ASKED) : Value.new(Held::Whole, label)
              follow(bytes, twin, Trace.new(b, e, held), budget, found)
            end
          end
          return sources if found.empty?
          sources + found.map { |label, spans| {spans.uniq!.sort!, label} }
        end

        # `location` where a script keeps it, whole or taken apart: `var l=location`, `const{search:q}=window.location`.
        # The one before is asked for first: every script says `location`, and few keep it.
        class_getter location_kept : Regex { Utf8.tolerant(/location(?<==location|= location|window\.location|document\.location|self\.location|globalThis\.location)(?=\s*+(?:[;,\n}]|\z))/) }
        # What stands in front of it. The groups are the names, or the name.
        class_getter location_keeper : Regex { Utf8.tolerant(/(?:(\{[^{}=]{1,120}\})|(?<![\w$.])([\w$]{1,40}))\s*=\s*(?:(?<![\w$.])(?:window|self|document|globalThis)\s*\.\s*)?\z/) }
        class_getter location_member : Regex { Utf8.tolerant(/(?<![\w$])(search|hash|href)\s*(?::\s*([\w$]+)\s*)?(?=[,}])/) }
        MAX_LOCATIONS = 8

        # `sources` with what a script reads of the location through a name of its own.
        def self.with_location(code : String, kept : String, sources : SourceIndex, budget : Budget) : SourceIndex
          found = nil
          bytes = code.to_slice
          seen = 0
          code.scan(location_kept) do |m|
            break if (seen += 1) > MAX_LOCATIONS || budget.spent?
            at = m.byte_begin(0)
            from = {at - 200, 0}.max
            keeper = location_keeper.match(Utf8.text(bytes[from, at - from])) || next
            found ||= {} of String => Array({Int32, Int32})
            twin = Twin.new(bytes, kept.to_slice)
            if names = keeper[1]?
              names.scan(location_member) do |part|
                name = (part[2]? || part[1]).to_slice
                read_kept(bytes, twin, Keeper.new(name, m.byte_end(0), Value.new(Held::Whole, "location.#{part[1]}"), false), budget, found)
              end
            else
              location_reads(bytes, twin, keeper[2], from + keeper.byte_begin(2), m.byte_end(0), budget, found)
            end
          end
          found.nil? || found.empty? ? sources : sources + found.map { |label, spans| {spans.uniq!.sort!, label} }
        end

        # Adds what reads the value of `keeper`, and what is made of it.
        private def self.read_kept(bytes : Bytes, twin : Twin, keeper : Keeper, budget : Budget, found : Hash(String, Array({Int32, Int32}))) : Nil
          uses = [] of Trace
          each_reader(bytes, twin, keeper, budget) do |use|
            (found[use.value.tag] ||= [] of {Int32, Int32}) << {use.b, use.e} if use.value.text?
            uses << use
          end
          follow(bytes, twin, uses, budget, found)
        end

        # Adds each `l.search` behind the `l=location` at `start`, which ends at `from`.
        private def self.location_reads(bytes : Bytes, twin : Twin, name : String, start : Int32, from : Int32, budget : Budget,
                                        found : Hash(String, Array({Int32, Int32}))) : Nil
          budget.steps -= NAME_SPAN
          uses = 0
          each_word(bytes[0, {from + NAME_SPAN, bytes.size}.min], name.to_slice, from) do |b, stop|
            next unless m = location_read.match(Utf8.text(bytes[stop, {READ_SPAN, bytes.size - stop}.min]))
            next if m[1]?.nil? && DECLARES.any? { |word| word_before?(bytes, from, b, word) }
            break if (uses += 1) > MAX_USES || budget.spent?
            next unless in_scope?(bytes, start, b) && declared_at(bytes, start, b, name) == start
            break unless m[1]? # another value
            e = stop + m.byte_end(0)
            label = "location.#{m[1]}"
            (found[label] ||= [] of {Int32, Int32}) << {b, e}
            follow(bytes, twin, Trace.new(b, e, Value.new(Held::Whole, label)), budget, found)
          end
        end

        # What reads a part of the location behind its name, or gives the name something else.
        class_getter location_read : Regex { Utf8.tolerant(/\A\s*+(?:\.\s*+(search|hash|href)\b(?!\s*+=(?!=))|=(?![=>]))/) }
        READ_SPAN = 40
        DECLARES  = {"var", "let", "const"}.map(&.to_slice)

        # Yields where the name `word` stands from `i` on, no member of anything, and where it ends.
        private def self.each_word(bytes : Bytes, word : Bytes, i : Int32, & : Int32, Int32 ->) : Nil
          while b = AsciiBytes.index(bytes, word, i)
            i = b + word.size
            next if (b > 0 && (bytes[b - 1] == '.'.ord || ident_char?(bytes[b - 1].unsafe_chr))) || word_end(bytes, i, {i + 1, bytes.size}.min) > i
            yield b, i
          end
        end

        # What is left of what the scripts of one page may cost. Real ones keep a handful of values and have tens
        # of functions that give one back. `steps` are bytes looked at, more or less.
        class Budget
          property kept = 128
          property returns = 128
          property steps : Int32

          def initialize(@steps = 2_000_000)
          end

          # What the names of patterns may cost, `const{page:a,size:b}=…`, which are many at once and mostly numbers.
          getter patterns : Budget { Budget.new(1_000_000) }

          def spent? : Bool
            kept <= 0 || steps <= 0
          end
        end

        # The steps that a name takes which turns out to be another, and one that is read.
        TRY_STEPS = 1_000
        USE_STEPS = 4_000

        # Adds to `found` what reads the value `trace`, one name after the other.
        private def self.follow(bytes : Bytes, twin : Twin, trace : Trace, budget : Budget, found : Hash(String, Array({Int32, Int32}))) : Nil
          follow(bytes, twin, [trace], budget, found)
        end

        private def self.follow(bytes : Bytes, twin : Twin, left : Array(Trace), budget : Budget, found : Hash(String, Array({Int32, Int32}))) : Nil
          while (trace = left.shift?) && !budget.spent?
            keepers = kept_under(bytes, twin, trace, budget) || next
            own = keepers.size > 1 ? budget.patterns : budget
            keepers.each do |keeper|
              own.kept -= 1
              each_reader(bytes, twin, keeper, own) do |use|
                (found[use.value.tag] ||= [] of {Int32, Int32}) << {use.b, use.e} if use.value.text?
                left << use
              end
            end
          end
        end

        # The variable, or the `function` when a call of it gives the value back, that holds something of the
        # source for the code from `from` on.
        private record Keeper, name : Bytes, from : Int32, value : Value, function : Bool do
          # Is it the text itself, and not what asks for one?
          def text? : Bool
            !function && value.text?
          end

          # How far behind it that is looked for.
          def span : Int32
            function ? CALL_SPAN : NAME_SPAN
          end
        end

        # What the value `trace` is given to: one name, or those of a pattern that takes it apart.
        private def self.kept_under(bytes : Bytes, twin : Twin, trace : Trace, budget : Budget) : Array(Keeper)?
          lo, stop = statement_bounds(bytes, trace.b, trace.e)
          return if numbered?(bytes, twin, lo, trace.b)
          trace = out_of_pattern(bytes, lo, stop, trace) || return
          equals, around = given_at(bytes, lo, trace.b) || return
          start, k, value = path_start(bytes, trace.b, lo), trace.e, trace.value
          start = trace.b if bytes[trace.b] == '/'.ord # `return/q=(.*)/.exec(…)`
          loop do
            k, value = members(bytes, twin, k, stop, value) || return
            break unless open = around.shift?
            start, k, value = out_of(bytes, lo, open, start, k, stop, value) || return
          end
          value = alone(bytes, twin, equals, start, k, stop, value) || return
          return assigned(bytes, lo, equals, k, value) if bytes[equals] == '='.ord && bytes[equals + 1] != '>'.ord
          return if (budget.returns -= 1) < 0
          given_back(bytes, equals, k).try { |(name, from)| [Keeper.new(name, from, value, true)] }
        end

        private def self.assigned(bytes : Bytes, lo : Int32, equals : Int32, k : Int32, value : Value) : Array(Keeper)?
          name = plain_name(bytes, lo, equals)
          name ? [Keeper.new(name, k, value, false)] : taken_apart(bytes, equals, k, value)
        end

        # `const{searchParams:p}=new URL(location.href)`, `const{next,q=""}=Object.fromEntries(…)`: the pattern in
        # front of the `=`, and its names. The groups are what is taken, and the name when it gets another.
        class_getter taken_pattern : Regex { Utf8.tolerant(/\{([^{};]{1,200})\}\s*\z/) }
        class_getter taken_part : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*(?::\s*([\w$]++)\s*)?(?:=(?![=>])[^,]{0,40}+)?(?=,|\z)/) }
        MAX_TAKEN = 8

        private def self.taken_apart(bytes : Bytes, equals : Int32, k : Int32, value : Value) : Array(Keeper)?
          return unless value.held.link? || value.held.table?
          names = JsScan.taken_pattern.match(Utf8.text(bytes[{equals - HEAD_WINDOW, 0}.max...equals])).try(&.[1]) || return
          found = [] of Keeper
          names.scan(JsScan.taken_part) do |m|
            break if found.size == MAX_TAKEN
            _, part = property(m[1].to_slice, k, value) || next
            found << Keeper.new((m[2]? || m[1]).to_slice, k, part, false)
          end
          found
        end

        # What `/[?&]q=([^&]*)/.exec(…)` or `new RegExp(…).exec(…)` gives of the value it is asked about, or the value itself
        # when it is not asked like that. The `=` in the pattern gives nothing to anybody.
        private def self.out_of_pattern(bytes : Bytes, lo : Int32, hi : Int32, trace : Trace) : Trace?
          return trace unless trace.value.text?
          open = skip_space_back(bytes, path_start(bytes, trace.b, lo), lo) - 1
          return trace unless open > lo && bytes[open] == '('.ord && call_name(bytes, lo, open) == EXEC
          stop = skip_space_back(bytes, open, lo)
          from = {stop - PATTERN_SPAN, lo}.max
          dot = stop - EXEC.size - 1
          if dot > lo && bytes[dot] == '.'.ord && bytes[dot - 1] == ')'.ord
            made = open_of(bytes, dot - 1, lo) || return trace
            start = call_start(bytes, word_start(bytes, skip_space_back(bytes, made, lo), lo), lo)
          elsif found = JsScan.asked_with.match(Utf8.text(bytes[from...stop]))
            return if words_only?(found)
            start = from + found.byte_begin(0)
          else
            return trace
          end
          Trace.new(start, close_of(bytes, open, hi), trace.value.piece)
        end

        # Where the `=` stands that gives the value at `b` to something, or the last letter of the `return` or
        # the `=` of the `=>` that gives it back, and each `(` between the two, inner first.
        private def self.given_at(bytes : Bytes, lo : Int32, b : Int32) : {Int32, Array(Int32)}?
          around = [] of Int32
          each_around(bytes, lo, b) do |i|
            case bytes[i]
            when '('.ord then around << i
            when '='.ord
              return {i, around} if operator_start(bytes, lo, i) == i || bytes[i + 1] == '>'.ord
            else return
            end
          end
          first = skip_space(bytes, lo, b)
          stop = word_end(bytes, first, b)
          if bytes[first, stop - first] == IF # `if(m)return m[1]`
            first = skip_space(bytes, closed_at(bytes, skip_space(bytes, stop, b), b) || return, b)
            stop = word_end(bytes, first, b)
          end
          {stop - 1, around} if bytes[first, stop - first] == RETURN
        end

        # The name of a function that gives a value back at `at` (see `given_at`), and where its body ends. `k` is
        # the end of the value.
        private def self.given_back(bytes : Bytes, at : Int32, k : Int32) : {Bytes, Int32}?
          return named(bytes, at).try { |name| {name, k} } if bytes[at] == '='.ord
          floor = {at - NAME_SPAN, 0}.max
          depth = blocks = 0
          i = at
          while (i -= 1) >= floor
            case bytes[i]
            when '}'.ord then depth += 1
            when '{'.ord
              next depth -= 1 if depth > 0
              if name = named(bytes, i)
                return {name, handler_end(bytes, i, NAME_SPAN) + 1}
              end
              return unless (blocks += 1) < MAX_BLOCKS && JsScan.block_head.matches?(Utf8.text(bytes[{i - HEAD_WINDOW, 0}.max...i]))
            end
          end
        end

        MAX_BLOCKS = 6

        # What opens a block that is no function's: `if(…)`, `for(…)`, `else`, `try`.
        class_getter block_head : Regex { Utf8.tolerant(/(?:\b(?:if|for|while|switch|catch)\s*\((?:[^()]|\((?:[^()]|\([^()]*+\))*+\))*+\)|\b(?:else|try|finally|do))\s*\z/) }

        # `function param(n){`, `param=function(n){`, `const param=n=>`
        class_getter function_head : Regex { Utf8.tolerant(/(?:\bfunction\s+([\w$]++)\s*\([^()]*+\)|(?<![.\w$])([\w$]++)\s*=\s*(?:async\b\s*)?(?:function\b\s*[\w$]*+\s*\([^()]*+\)|(?:\([^()]*+\)|[\w$]++)\s*(?:=>)?))\s*\z/) }

        # The function whose body begins at `at`, a `{` or the `=` of its `=>`. Not one a minifier named: the
        # same letter is some other function's a few lines on.
        private def self.named(bytes : Bytes, at : Int32) : Bytes?
          m = JsScan.function_head.match(Utf8.text(bytes[{at - HEAD_WINDOW, 0}.max...at])) || return
          name = (m[1]? || m[2]).to_slice
          name if name.size > 2
        end

        # The variable in front of the `=` at `equals`. A member is anybody's to write.
        private def self.plain_name(bytes : Bytes, lo : Int32, equals : Int32) : Bytes?
          stop = skip_space_back(bytes, equals, lo)
          start = word_start(bytes, stop, lo)
          return if start == stop || bytes[start].unsafe_chr.ascii_number? || (start > 0 && bytes[start - 1] == '.'.ord)
          bytes[start, stop - start]
        end

        # Methods of a string, or of the list it was split into, that give a piece of it.
        PIECES = {"slice", "substr", "substring", "split", "trim", "toString", "toLowerCase", "toUpperCase", "pop", "shift", "at", "match"}.map(&.to_slice)
        # Those that give all of it.
        COPIES = {"trim", "toString", "toLowerCase", "toUpperCase"}.map(&.to_slice)

        MATCH = "match".to_slice

        # What the members behind a value that ends at `k` make of it, and where they end. Nil for one that is
        # not known to give the value on.
        private def self.members(bytes : Bytes, twin : Twin, k : Int32, hi : Int32, value : Value) : {Int32, Value}?
          while i = member_at(bytes, k, hi)
            if bytes[i] == '.'.ord
              k, value = member(bytes, twin, i, hi, value) || return
            else
              close = close_of(bytes, i, hi)
              signed = signed?(value)
              return unless value.held.part? || value.held.table? || signed
              # Of `location.hash.split("/")` the first still has the `#`.
              value = value.piece unless signed && JsScan.first.matches?(twin.text_at(i, INDEX_SPAN))
              k = close
            end
          end
          {k, value}
        end

        # Where the `.` or the `[` of a member behind `k` stands.
        private def self.member_at(bytes : Bytes, k : Int32, hi : Int32) : Int32?
          i = skip_space(bytes, k, hi)
          i += 1 if i + 1 < hi && bytes[i] == '?'.ord && bytes[i + 1] == '.'.ord
          i if i < hi && bytes[i].in?('.'.ord, '['.ord)
        end

        private def self.member(bytes : Bytes, twin : Twin, dot : Int32, hi : Int32, value : Value) : {Int32, Value}?
          start = skip_space(bytes, dot + 1, hi)
          stop = word_end(bytes, start, hi)
          name = bytes[start, stop - start]
          open = skip_space(bytes, stop, hi)
          return property(name, stop, value) unless open < hi && bytes[open] == '('.ord
          close = close_of(bytes, open, hi)
          return queried(name, close, value) if value.held.query?
          return unless value.text?
          return {close, value} if COPIES.includes?(name)
          if whole = with_sign(twin, dot, value)
            return {close, whole}
          end
          {close, value.piece} if gives_piece?(bytes, twin, name, open, value) && (!whole_link?(value) || part_taken?(bytes, dot, hi))
        end

        # The `location.hash` or the `location.search` that the call at `dot` leaves its first sign, or nil.
        private def self.with_sign(twin : Twin, dot : Int32, value : Value) : Value?
          if whole_link?(value)
            Value.new(Held::Whole, "location.hash") if JsScan.hash_of.matches?(twin.text_at(dot, SIGN_WINDOW))
          elsif signed?(value)
            value if JsScan.whole_kept.matches?(twin.text_at(dot, SIGN_WINDOW))
          end
        end

        # Is it a `location.hash` or a `location.search` with its first sign?
        private def self.signed?(value : Value) : Bool
          value.held.whole? && SIGNED.includes?(value.label)
        end

        INDEX_SPAN = 12
        class_getter first : Regex { /\A\[\s*0\s*\]/ }
        # What leaves it in place, and the list that its first part is taken from.
        class_getter whole_kept : Regex { Utf8.tolerant(%r{#{JsScan.keeps_sign}|\A\.split\s*\(\s*(?:"[^"#]*"|'[^'#]*')\s*\)(?!\s*[\[.])}) }

        # `params.get("next")`, and `params.entries()`, which is as good as the parameters themselves.
        private def self.queried(name : Bytes, close : Int32, value : Value) : {Int32, Value}?
          return {close, value} if name == ENTRIES
          {close, value.piece} if name.in?(GET, GET_ALL)
        end

        private def self.whole_link?(value : Value) : Bool
          value.held.whole? && WHOLE_LINK.includes?(value.label)
        end

        # Does the method `name` that is called at `open` give a piece of the text that can hold anything?
        private def self.gives_piece?(bytes : Bytes, twin : Twin, name : Bytes, open : Int32, value : Value) : Bool
          return !JsScan.own_piece.matches?(twin.text_at(open, MARKUP_WINDOW)) if whole_link?(value) && name != MATCH
          return false if whole_link?(value) && JsScan.own_front.matches?(twin.text_at(open, MARKUP_WINDOW))
          return cuts?(twin, name, open) unless PIECES.includes?(name)
          name != MATCH || !words_only?(Utf8.text(bytes[open, {PATTERN_SPAN, bytes.size - open}.min]).match(JsScan.asked_for))
        end

        # `url.searchParams`, `url.hash`, of a kept `document.location` what is not its host, and any of the
        # parameters that are an object.
        private def self.property(name : Bytes, stop : Int32, value : Value) : {Int32, Value}?
          return (name == LENGTH ? nil : {stop, value.piece}) if value.held.table?
          return unless value.held.link? || value.label == DOCUMENT_LOCATION
          case name
          when HASH          then {stop, Value.new(Held::Whole, "location.hash")}
          when SEARCH        then {stop, Value.new(Held::Whole, "location.search")}
          when SEARCH_PARAMS then {stop, value.copy_with(held: Held::Query)} if value.held.link?
          when HREF          then {stop, value} if value.held.whole?
          end
        end

        DOCUMENT_LOCATION = "document.location"
        GET_ALL           = "getAll".to_slice
        ENTRIES           = "entries".to_slice
        SEARCH_PARAMS     = "searchParams".to_slice
        HASH              = "hash".to_slice
        HREF              = "href".to_slice
        SEARCH            = "search".to_slice

        # What a split of the page's own URL leaves is its own, without the scheme, or the host alone.
        class_getter own_piece : Regex { Utf8.tolerant(%r{\A\(\s*["'`](?:(?:(?:https?)?:(?://)?|//)["'`]\s*\)|/["'`]\s*\)\s*\[\s*[0-2]\s*\]|\s*[\w$.]{1,40}\.length\s*\))}) }

        # A match of nothing but what it begins with: `.match(/(^[^#]*)/)`, `.match(/^https?:\/\/[^\/]+/)`. Not one that
        # goes on into the hash (`/^.*$/`, `/^[^#]*#.*/`), or that has a second choice (`/^.*next=|[^=]+$/`).
        class_getter own_front : Regex do
          char = %r{[^/\\\n()\[.#|]|\.(?![*+]|\x7B)|\\[^SWDxu\n]|\[(?!\^)(?:[^\]\\\n#]|\\[^SWDxu\n])++\]|\[\^(?=[^\]\n]*[#?/])(?:[^\]\\\n]|\\.)++\]}
          Utf8.tolerant(%r{\A\(\s*/(?:\^\((?!\?)|\(\^|\^(?!\((?!\?:)))(?:#{char}|\)|\(\?:(?:#{char}|\|)*+\))*+/[a-z]*\s*\)})
        end

        # The pattern of `.match(/…/)`, and of `/…/.exec(`.
        class_getter asked_for : Regex { Utf8.tolerant(%r{\A\(\s*/((?:[^/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*+\])++)/}) }
        class_getter asked_with : Regex { Utf8.tolerant(%r{/((?:[^/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*+\])++)/[a-z]*\.exec\s*\z}) }
        PATTERN_SPAN = 200

        # Does each group of the pattern take only digits, or letters and what a word has: `/page=(\d+)/`? The path
        # and the markup have nothing to fear from those.
        class_getter group_start : Regex { Utf8.tolerant(/(?<!\\)\((?!\?)/) }
        class_getter word_group : Regex { Utf8.tolerant(/(?<!\\)\((?:(?:[\w\-]|\\[dw]|\[(?!\^)(?:[\w\-]|\\[dw\-])++\])(?:[+*?]++|\{\d*+,?+\d*+\})?+|\|)++\)/) }

        private def self.words_only?(found : Regex::MatchData?) : Bool
          return false unless pattern = found.try(&.[1])
          groups = pattern.scan(JsScan.word_group).size
          groups > 0 && groups == pattern.scan(JsScan.group_start).size
        end

        # Does the call of `name` at `open` only take the `#` or the `?` off, or put spaces back
        # (`.replace(/\+/g," ")`)? Any other replacement may be there to make the value harmless.
        class_getter cut : Regex { Utf8.tolerant(%r{\A\(\s*(?:/\^?(?:\\?[#?+]|\[[#?\\+]+\])/g?|["'][#?+]["'])\s*,}) }

        private def self.cuts?(twin : Twin, name : Bytes, open : Int32) : Bool
          return false unless name.in?(SEARCHES[0], SEARCHES[1])
          JsScan.cut.matches?(twin.text_at(open, MARKUP_WINDOW))
        end

        # What gives a text back as it is, or read as what it is.
        DECODES = {"decodeURIComponent", "decodeURI", "unescape", "String"}.map(&.to_slice)
        EXEC    = "exec".to_slice
        IF      = "if".to_slice
        PARAMS  = "URLSearchParams".to_slice
        URL     = "URL".to_slice
        PARSE   = "parse".to_slice
        TABLE   = "fromEntries".to_slice

        # The value at [start, k) out of the bracket at `open` around it: of a plain group, or of a call that is
        # known to give it on. Then where that starts and ends, and what it is.
        private def self.out_of(bytes : Bytes, lo : Int32, open : Int32, start : Int32, k : Int32, hi : Int32, value : Value) : {Int32, Int32, Value}?
          leads = skip_space(bytes, open + 1, hi) == start
          stop = skip_space_back(bytes, open, lo)
          first = word_start(bytes, stop, lo)
          close = close_of(bytes, open, hi)
          if first < stop && bytes[first, stop - first] != RETURN
            return unless leads || word_before?(bytes, open, start, NEW)
            return if bytes[first, stop - first] == PARSE && !parser?(bytes, lo, first, start, k, value)
            made_of(bytes[first, stop - first], value).try { |made| {call_start(bytes, first, lo), close, value.copy_with(held: made)} }
          elsif leads && fallback_end(bytes, k, hi) == close - 1 && (first < stop || !closes?(bytes, lo, stop))
            {open, close, value}
          end
        end

        # Past what stands in for a match that there is none of, `(re.exec(url)||[,""])[1]`, or for a text.
        private def self.fallback_end(bytes : Bytes, k : Int32, hi : Int32) : Int32
          k = default_end(bytes, skip_space(bytes, k, hi), hi)
          return k unless k + 2 < hi && bytes[k] == '|'.ord && bytes[k + 1] == '|'.ord
          list = skip_space(bytes, k + 2, hi)
          list < hi && bytes[list] == '['.ord ? skip_space(bytes, close_of(bytes, list, hi), hi) : k
        end

        # Does a bracket close in front of `stop`, so that the `(` there calls what is in it, `(a||b)(c)`?
        private def self.closes?(bytes : Bytes, lo : Int32, stop : Int32) : Bool
          stop > lo && bytes[stop - 1].in?(')'.ord, ']'.ord)
        end

        # Where the call starts whose last name starts at `first`: `new window.URL(`.
        private def self.call_start(bytes : Bytes, first : Int32, lo : Int32) : Int32
          first = path_start(bytes, first, lo)
          before = skip_space_back(bytes, first, lo)
          word_before?(bytes, lo, before, NEW) ? word_start(bytes, before, lo) : first
        end

        # Is it a parser of parameters or of JSON whose `parse` starts at `first`, and not `semver.parse(…)`? The names that a
        # minifier leaves count for the query as it is, or without its `?`.
        class_getter parser : Regex { Utf8.tolerant(/(?<![\w$])(?:JSON|_?qs|query_?-?string\w*)(?:\.default)?\.\z/i) }
        class_getter short_parser : Regex { Utf8.tolerant(/(?<![\w$.])[\w$]{1,3}(?:\(\))?(?:\.default|\.[a-zA-Z])?\.\z/) }
        class_getter cut_there : Regex { Utf8.tolerant(/\.(?:slice|substr(?:ing)?|replace)\s*\([^()]*+\)\s*\z/) }

        private def self.parser?(bytes : Bytes, lo : Int32, first : Int32, start : Int32, k : Int32, value : Value) : Bool
          front = Utf8.text(bytes[{first - HEAD_WINDOW, lo}.max...first])
          return true if JsScan.parser.matches?(front)
          return false unless value.label == "location.search" && JsScan.short_parser.matches?(front)
          value.held.whole? || JsScan.cut_there.matches?(Utf8.text(bytes[start...k]))
        end

        # What the function `name` makes of a value. `qs.parse(location.search)` is an object of its parameters.
        private def self.made_of(name : Bytes, value : Value) : Held?
          return (Held::Table if value.held.query? && name == TABLE) unless value.text?
          case name
          when PARAMS then Held::Query
          when URL    then Held::Link if value.held.whole?
          when EXEC   then Held::Part
          when PARSE  then Held::Table if parameters?(value)
          else             value.held if DECODES.includes?(name)
          end
        end

        private def self.parameters?(value : Value) : Bool
          value.held.part? || (value.held.whole? && !WHOLE_LINK.includes?(value.label))
        end

        # What the variable holds when the value at [start, k) is not all it is given: one of two
        # (`a||b`, `c?a:b`), or a piece of a longer text.
        private def self.alone(bytes : Bytes, twin : Twin, equals : Int32, start : Int32, k : Int32, hi : Int32, value : Value) : Value?
          first = bytes[equals + 1] == '>'.ord ? equals + 2 : equals + 1
          before = given_behind(bytes, twin, first, start) || return
          i = skip_space(bytes, k, hi)
          after = i < hi ? bytes[i] : ','.ord.to_u8
          after = '`'.ord.to_u8 if i > k && twin.text_at(k, 1) == "}" # `${q}`, whose brackets are blank here
          return unless goes_on?(bytes, i, after, hi)
          return value unless TEXTS.includes?(before) || TEXTS.includes?(after)
          # Not by the condition in `q?"/"+q:"/"`.
          own = (first...start).reverse_each.find { |at| bytes[at].in?(CHOOSES) && bytes[at + 1]? != '.'.ord } || first
          based = (own...start).any? { |at| ident_char?(bytes[at].unsafe_chr) }
          into_text(value, before, twin.strings_in({first, start - WINDOW}.max, start).strip.rchop("${"), based)
        end

        CHOOSES = "?:|&".to_slice

        # What a text holds that the script puts `value` into, behind what it has `written` itself.
        # `based` when a name stands in front of that (`base+"/"+q`).
        private def self.into_text(value : Value, before : UInt8, written : String, based : Bool) : Value?
          return unless value.text?
          return if whole_link?(value) && written.includes?('?')
          # It opens with the value, or with a scheme alone.
          return value if !TEXTS.includes?(before) || (written.empty? ? before == '`'.ord : value.held.part? && JsScan.scheme_only.matches?(written) && !(based && written == "/"))
          value.copy_with(held: ends_path?(value, written) ? Held::Path : Held::Mixed)
        end

        private def self.ends_path?(value : Value, written : String) : Bool
          return JsScan.own_folder.matches?(written) if value.held.part?
          value.held.path? && written.empty?
        end

        # What stands in front of the value at `start`, which begins at `first`: `=`, the operators that let one
        # of two through, or what puts texts together.
        private def self.given_behind(bytes : Bytes, twin : Twin, first : Int32, start : Int32) : UInt8?
          front = skip_space_back(bytes, start, first)
          return '='.ord.to_u8 if front == first
          return '`'.ord.to_u8 if start - front > 1 && twin.text_at(start - 2, 2) == "${"
          before = bytes[front - 1]
          return if DOUBLED.includes?(before) && !(front - 2 >= first && bytes[front - 2] == before)
          before if FRONTS.includes?(before)
        end

        # Does what follows a value at `i` let it through? Not `location.hash?a:b`, `h|0`, `h||x?a:b` and `h+"x"==y`.
        private def self.goes_on?(bytes : Bytes, i : Int32, after : UInt8, hi : Int32) : Bool
          return bytes[i + 1]? == after && !chosen_by?(bytes, i + 2, hi) if after.in?('?'.ord, '|'.ord)
          return !chosen_by?(bytes, i + 1, hi, compared: true) if after == '+'.ord
          BEHINDS.includes?(after)
        end

        # `/api/users/`, with a host or a value for one in front.
        class_getter own_folder : Regex { Utf8.tolerant(%r{\A(?:\$\{\s*\}|https?://[^/?#\s]+)?/[^?#&<>\s]*\z}) }

        FRONTS  = "=?:|&+`".to_slice
        BEHINDS = ",:)`".to_slice
        DOUBLED = "|&".to_slice
        TEXTS   = "+`".to_slice # `"<b>"+q+"</b>"`, and the ends of a template

        # Is what stands before `i` in the same value only asked to choose, `…?a:b`, or `compared` with something?
        private def self.chosen_by?(bytes : Bytes, i : Int32, hi : Int32, compared = false) : Bool
          while i < hi
            case bytes[i]
            when '\\'.ord         then i += 1
            when '('.ord, '['.ord then next i = close_of(bytes, i, hi)
            when '?'.ord
              return true unless bytes[i + 1]?.in?('?'.ord, '.'.ord)
              i += 1
            when '|'.ord, '&'.ord                            then compared = false
            when '='.ord                                     then return true if compared && bytes[i + 1]? == '='.ord
            when ','.ord, ')'.ord, ']'.ord, ':'.ord, ';'.ord then return false
            end
            i += 1
          end
          false
        end

        # Yields what reads the variable `kept` in the code behind it, until the value is looked at. Of a function, each
        # call of it. What asks a function or a list of parameters for the same text again has it looked at already.
        private def self.each_reader(bytes : Bytes, twin : Twin, kept : Keeper, budget : Budget, & : Trace ->) : Nil
          hi = {bytes.size, kept.from + kept.span}.min
          asked = Set(String).new
          each_use(bytes, kept, budget, hi) do |b, e|
            use = read_as(bytes, twin, b, e, hi, kept) || next
            if kept.value.held.table?
              return if checked_whole?(bytes, use)
              if given?(bytes, use.e, hi)
                name = member_given(bytes, twin, use, kept) || return # `q[k]=…`, any of them
                asked << name unless defaulted?(bytes, twin, use, kept, name, hi)
                next
              end
            end
            seen = settled?(bytes, twin, use, asked)
            return if seen && kept.text?
            yield use unless seen || requested?(bytes, use)
          end
        end

        # Does something else go into what ends at `e`? `params.page=parseInt(params.page,10)||1`
        private def self.given?(bytes : Bytes, e : Int32, hi : Int32) : Bool
          k = skip_space(bytes, e, hi)
          k < hi && bytes[k] == '='.ord && !bytes[k + 1]?.in?('='.ord, '>'.ord)
        end

        # The member of an object that is given something, as the script writes it. Nil when its name is a variable's.
        private def self.member_given(bytes : Bytes, twin : Twin, use : Trace, kept : Keeper) : String?
          open = member_at(bytes, use.b + kept.name.size, use.e) || return
          return if bytes[open] == '['.ord && !bytes[skip_space(bytes, open + 1, use.e)]?.in?(QUOTES)
          twin.text_at(use.b, use.e - use.b)
        end

        # `if(!p.next)p.next="/home"` and `p.next=p.next||"/home"` leave the visitor's own in it.
        private def self.defaulted?(bytes : Bytes, twin : Twin, use : Trace, kept : Keeper, name : String, hi : Int32) : Bool
          return true if missing?(bytes, name.to_slice, kept.from, use.b)
          k = skip_space(bytes, skip_space(bytes, use.e, hi) + 1, hi)
          return false unless twin.text_at(k, name.bytesize) == name
          k = skip_space(bytes, k + name.bytesize, hi)
          k + 1 < hi && bytes[k] == bytes[k + 1] && bytes[k].in?('|'.ord, '?'.ord)
        end

        # `if(!isValid(params))return`: the object itself is looked at, and all that is in it.
        private def self.checked_whole?(bytes : Bytes, use : Trace) : Bool
          return false unless use.value.held.table?
          lo, hi = statement_bounds(bytes, use.b, use.e)
          around = calls_in(bytes, lo, hi).select(&.holds?(use.b))
          around.any?(&.kind.condition?) && around.any? { |call| JsScan.checker.matches?(Utf8.text(call_name(bytes, lo, call.open))) }
        end

        # Yields where the variable `kept` stands in the code up to `hi`, until something else is given to it.
        private def self.each_use(bytes : Bytes, kept : Keeper, budget : Budget, hi : Int32, & : Int32, Int32 ->) : Nil
          from = last = kept.from
          over = hi
          uses = 0
          budget.steps -= hi - from
          each_named(bytes, kept.name, from, hi) do |b, e|
            return if b >= over || (budget.steps -= TRY_STEPS) < 0
            k = skip_space(bytes, e, hi)
            passed = names_variable?(bytes, from, b, k, hi) ? body_behind(bytes, from, b, k, hi) : e
            next passed if passed
            return if (uses += 1) > MAX_USES || own_site?(bytes, last, b)
            budget.steps -= USE_STEPS
            last = e
            if given_anew?(bytes, from, b, k, hi, kept.function)
              k, stop = given_again(bytes, kept, from, b, k, hi) || return
              over = {over, stop}.min
              next k
            end
            yield b, e
            nil
          end
        end

        # Where to go on reading the variable `kept` that is given something at `b`, with `k` behind it, and where that ends:
        # behind the block that has one of its own, behind a value for when there is none (`if(!next)next="/home"`), and
        # to the end of what is made of the value itself (`hash=hash.slice(1)`), which is another one from there on.
        private def self.given_again(bytes : Bytes, kept : Keeper, from : Int32, b : Int32, k : Int32, hi : Int32) : {Int32, Int32}?
          return if kept.function
          if word = DECLARED_BY.find { |declared| word_before?(bytes, from, b, declared) }
            return block_behind(bytes, from, b, hi, word == VAR).try { |stop| {stop, hi} }
          end
          return unless k < hi && bytes[k] == '='.ord
          return {k, hi} if missing?(bytes, kept.name, from, b)
          stop = {handler_end(bytes, k + 1, hi - k - 1), statement_bounds(bytes, b, k)[1]}.min
          {k, stop} if word_in?(bytes, kept.name, k + 1, stop)
        end

        # Where the block around `b` ends that is opened behind `from`. A `var` belongs to the function, and not to an `if(…){`.
        private def self.block_behind(bytes : Bytes, from : Int32, b : Int32, hi : Int32, function : Bool) : Int32?
          depth = 0
          floor = {b - HANDLER_WINDOW, from}.max
          i = b
          while (i -= 1) >= floor
            case bytes[i]
            when '}'.ord then depth += 1
            when '{'.ord
              next depth -= 1 if depth > 0
              return if function && JsScan.block_head.matches?(Utf8.text(bytes[{i - HEAD_WINDOW, 0}.max...i]))
              return handler_end(bytes, i, hi - i)
            end
          end
        end

        # Is the variable `name` given something at `b` only when it has no value?
        class_getter missing : Regex { Utf8.tolerant(/(?:\bif\s*\(\s*(?:!\s*([\w$.]++)|([\w$.]++)\s*===?\s*(?:null|undefined|""|'')|(?:null|undefined|""|'')\s*===?\s*([\w$.]++))\s*\)\s*\{?|([\w$.]++)\s*\|\|\s*\()\s*\z/) }

        private def self.missing?(bytes : Bytes, name : Bytes, from : Int32, b : Int32) : Bool
          m = JsScan.missing.match(Utf8.text(bytes[{b - HEAD_WINDOW, from}.max...b])) || return false
          (1..4).any? { |i| m[i]?.try(&.to_slice) == name }
        end

        # Has the script looked at what `use` reads, there or, when it asks for the same text again, before?
        private def self.settled?(bytes : Bytes, twin : Twin, use : Trace, asked : Set(String)) : Bool
          if use.value.text? && looked_at?(bytes, use.b, use.e, whole_link?(use.value))
            asked << twin.text_at(use.b, use.e - use.b)
            return true
          end
          !asked.empty? && asked.includes?(twin.text_at(use.b, use.e - use.b))
        end

        # Does the code in [from, to) compare something with the site's own host? What is asked is mostly made of the
        # value: `a.href=next;if(a.host!==location.host)return;`. Not a name: `location.hostname==="localhost"`.
        class_getter own_site : Regex { Utf8.tolerant(/\blocation\.(?:host(?:name)?|origin)\b/) }

        private def self.own_site?(bytes : Bytes, from : Int32, to : Int32) : Bool
          return false unless to - from > 20
          Utf8.text(bytes[from, to - from]).scan(JsScan.own_site) do |m|
            return true if compared_behind?(bytes, from + m.byte_end(0), to) || compared_in_front?(bytes, from, from + m.byte_begin(0))
          end
          false
        end

        # `location.host===a.host`
        private def self.compared_behind?(bytes : Bytes, e : Int32, to : Int32) : Bool
          k = skip_space(bytes, e, to)
          return false unless k + 1 < to && bytes[k].in?('='.ord, '!'.ord) && bytes[k + 1] == '='.ord
          k = skip_space(bytes, bytes[k + 2]? == '='.ord ? k + 3 : k + 2, to)
          !bytes[k]?.in?(QUOTES)
        end

        # `a.host===location.host`
        private def self.compared_in_front?(bytes : Bytes, from : Int32, b : Int32) : Bool
          k = skip_space_back(bytes, path_start(bytes, b, from), from)
          return false unless k - 2 > from && bytes[k - 1] == '='.ord && bytes[k - 2].in?('='.ord, '!'.ord)
          k -= bytes[k - 3].in?('='.ord, '!'.ord) ? 3 : 2
          !bytes[{skip_space_back(bytes, k, from) - 1, 0}.max].in?(QUOTES)
        end

        QUOTES = {'"'.ord.to_u8, '\''.ord.to_u8, '`'.ord.to_u8}

        # Yields each word `name` in [from, hi), while the block that `from` stands in is open. The block says from
        # where on to go on looking, when that is behind the function that has a variable `name` of its own.
        private def self.each_named(bytes : Bytes, name : Bytes, from : Int32, hi : Int32, & : Int32, Int32 -> Int32?) : Nil
          depth = 0
          i = again = from
          while i < hi
            c = bytes[i]
            if ident_char?(c.unsafe_chr)
              stop = word_end(bytes, i, hi)
              again = yield(i, stop) || again if i >= again && bytes[i, stop - i] == name
              i = stop
              next
            end
            case c
            when '\\'.ord then i += 1
            when '{'.ord  then depth += 1
            when '}'.ord  then return if (depth -= 1) < 0
            end
            i += 1
          end
        end

        # Is the word at `b`, with `k` behind it, one of a variable: no member, and no key of an object?
        private def self.names_variable?(bytes : Bytes, from : Int32, b : Int32, k : Int32, hi : Int32) : Bool
          return false if b > from && bytes[b - 1] == '/'.ord # the flag of a pattern, `/\n/g`
          front = skip_space_back(bytes, b, from)
          return false if front > from && bytes[front - 1] == '.'.ord && !(front > from + 2 && bytes[front - 2] == '.'.ord)
          !(k < hi && bytes[k] == ':'.ord && front > from && bytes[front - 1].in?('{'.ord, ','.ord))
        end

        # Where the body of the function ends that has the word at `b` for a parameter: `e=>`, `(e,t)=>`,
        # `function(e){`, `([key,e])=>`. Nil when it is none.
        private def self.body_behind(bytes : Bytes, from : Int32, b : Int32, k : Int32, hi : Int32) : Int32?
          return handler_end(bytes, k + 2, hi - k - 2) if arrow_head?(bytes, k, hi)
          each_around(bytes, {b - HEAD_WINDOW, from}.max, b) do |i|
            next unless bytes[i] == '('.ord
            k = closed_at(bytes, i, {b + HEAD_WINDOW, hi}.min) || return
            k = skip_space(bytes, k, hi)
            return handler_end(bytes, k + 2, hi - k - 2) if arrow_head?(bytes, k, hi)
            return unless k < hi && bytes[k] == '{'.ord && !call_kind(bytes, {b - HEAD_WINDOW, from}.max, i).try(&.condition?)
            return handler_end(bytes, k, hi - k)
          end
          nil
        end

        private def self.arrow_head?(bytes : Bytes, k : Int32, hi : Int32) : Bool
          k + 1 < hi && bytes[k] == '='.ord && bytes[k + 1] == '>'.ord
        end

        # Is the variable at `b`, with `k` behind it, declared, given something else or, when it is no `function`, called there?
        private def self.given_anew?(bytes : Bytes, from : Int32, b : Int32, k : Int32, hi : Int32, function : Bool) : Bool
          return true if k < hi && bytes[k] == '='.ord && !bytes[k + 1]?.in?('='.ord, '>'.ord)
          return true if bytes[k, word_end(bytes, k, hi) - k] == OF # `for(t of list)`
          return true if !function && k < hi && bytes[k] == '('.ord
          DECLARED_BY.any? { |word| word_before?(bytes, from, b, word) } || unpacked?(bytes, from, b, k, hi)
        end

        DECLARED_BY = {"const", "let", "var", "function"}.map(&.to_slice)
        VAR         = "var".to_slice

        # Is the word at `b`, behind which `k` is, one that takes a part of an object: `const {id,html:t}=item`,
        # `[t,n]=useState()`, `for(const [id,t] of list)`?
        private def self.unpacked?(bytes : Bytes, from : Int32, b : Int32, k : Int32, hi : Int32) : Bool
          depth = 0
          k.upto({k + HEAD_WINDOW, hi}.min - 1) do |i|
            case bytes[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ';'.ord          then return false if (depth -= 1) < 0
            when ']'.ord, '}'.ord
              next if (depth -= 1) >= 0
              depth = 0
              after = skip_space(bytes, i + 1, hi)
              next unless after < hi && (bytes[after] == '='.ord || bytes[after, word_end(bytes, after, hi) - after] == OF)
              return !bytes[after + 1]?.in?('='.ord, '>'.ord) && !(bytes[i] == ']'.ord && index?(bytes, from, b))
            end
          end
          false
        end

        OF = "of".to_slice

        # Does the `[` around `b` pick something out of what stands in front of it, `o[t]=1`?
        private def self.index?(bytes : Bytes, from : Int32, b : Int32) : Bool
          each_around(bytes, {b - HEAD_WINDOW, from}.max, b) do |i|
            next unless bytes[i] == '['.ord
            return false if DECLARED_BY.any? { |word| word_before?(bytes, from, i, word) }
            front = skip_space_back(bytes, i, from)
            return front > from && (bytes[front - 1].in?(')'.ord, ']'.ord) || ident_char?(bytes[front - 1].unsafe_chr))
          end
          false
        end

        # Where the call of the function whose name ends at `e` ends, or nil when it is none, or one that asks about
        # another URL (`getParam("v",link.href)`).
        private def self.call_end(bytes : Bytes, e : Int32, hi : Int32) : Int32?
          open = skip_space(bytes, e, hi)
          return unless open < hi && bytes[open] == '('.ord
          close = closed_at(bytes, open, {open + CALL_ARGUMENTS, hi}.min) || return
          comma = nil
          i = open + 1
          while i < close - 1
            return if comma && ident_char?(bytes[i].unsafe_chr)
            comma ||= i if bytes[i] == ','.ord
            i = bytes[i].in?('('.ord, '['.ord) ? close_of(bytes, i, close) : i + 1
          end
          close
        end

        CALL_ARGUMENTS = 500

        # What is read off the variable at [b, e), or nil for a part of an object that says nothing.
        private def self.read_as(bytes : Bytes, twin : Twin, b : Int32, e : Int32, hi : Int32, kept : Keeper) : Trace?
          value = kept.value
          e = call_end(bytes, e, hi) || return if kept.function
          k = e
          while !value.text? || (k == e && value.label == DOCUMENT_LOCATION)
            break unless (i = member_at(bytes, k, hi)) && (bytes[i] == '.'.ord || value.held.table?)
            k, value = bytes[i] == '.'.ord ? member(bytes, twin, i, hi, value) || return : {close_of(bytes, i, hi), value.piece}
          end
          Trace.new(b, k, value)
        end

        # `$.get(location.pathname+q, …)`: what comes back is the server's. A part or a path is judged where it is asked
        # for, and so is one that is taken there (`"/pages/"+hash.slice(1)`).
        private def self.requested?(bytes : Bytes, use : Trace) : Bool
          return false unless use.value.held.whole? || use.value.held.mixed?
          return false if use.value.held.whole? && !whole_link?(use.value) && bytes[skip_space(bytes, use.e, bytes.size)]?.in?('.'.ord, '['.ord)
          lo, hi = statement_bounds(bytes, use.b, use.e)
          calls_in(bytes, lo, hi).any? { |call| call.kind.request? && call.holds?(use.b) }
        end

        # Does the script look at the value of the variable at [b, e): compare it with something, search it,
        # look it up, or ask a function about it? `if(next)` and `next!==null` only ask whether there is one, and
        # `new URL(href)` asks nothing of the page's own `link`.
        private def self.looked_at?(bytes : Bytes, b : Int32, e : Int32, link : Bool) : Bool
          lo, hi = statement_bounds(bytes, b, e)
          return false if word_before?(bytes, lo, b, TYPEOF)
          calls = calls_in(bytes, lo, hi)
          around = calls.select(&.holds?(b))
          there = JsScan.only_there.matches?(Utf8.text(bytes[e, {hi - e, THERE_WINDOW}.min]))
          if around.all?(&.kind.condition?)
            return true if grouped_end(bytes, lo, b, e, hi).try { |k| compared?(bytes, k, hi) }
            return !there && (compared?(bytes, e, hi) || matched?(bytes, lo, b, e, hi) || match_asked?(bytes, lo, b, e, hi))
          end
          return true if matched?(bytes, lo, b, e, hi) || (!there && asked_there?(bytes, lo, b, e, hi))
          around.any?(&.kind.url?) ? !link : asked_by?(bytes, lo, b, hi, around)
        end

        # `ALLOWED.some(a=>next.startsWith(a))`
        private def self.asked_there?(bytes : Bytes, lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          compared?(bytes, e, hi) || (arrow_before?(bytes, lo, b) && match_asked?(bytes, lo, b, e, hi))
        end

        private def self.arrow_before?(bytes : Bytes, lo : Int32, b : Int32) : Bool
          k = skip_space_back(bytes, b, lo)
          k - 2 >= lo && bytes[k - 1] == '>'.ord && bytes[k - 2] == '='.ord
        end

        # Does one of the calls `around` the value at `b` ask about it?
        private def self.asked_by?(bytes : Bytes, lo : Int32, b : Int32, hi : Int32, around : Array(Call)) : Bool
          outer = nil
          around.any? do |call|
            next !outer.nil? && decides?(bytes, call, b, outer.close + 1) if call.kind.condition?
            outer = call
            asked?(bytes, lo, call, hi)
          end
        end

        # `PAGES[next]`, `"home"===next`, `next in PAGES`. Not `null!=next`.
        private def self.matched?(bytes : Bytes, lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          lookup_key?(bytes, lo, b) || within?(bytes, e, hi) ||
            (compared_before?(bytes, lo, b) && !JsScan.nothing_before.matches?(Utf8.text(bytes[{b - THERE_WINDOW, lo}.max...b])))
        end

        class_getter nothing_before : Regex { Utf8.tolerant(/(?:(?<![\w$.])(?:null|undefined|void 0)|""|'')\s*[!=]==?\s*\z/) }

        # `if(next.match(/^\/\w/))`, `ALLOWED.some(re=>next.match(re))`. Not `if(m=next.match(…))`, which takes something out.
        private def self.match_asked?(bytes : Bytes, lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          k = member_end(bytes, e, hi)[0]
          return false unless k < hi && bytes[k].in?(')'.ord, '|'.ord)
          stop = skip_space_back(bytes, k, e)
          return false unless stop > e && bytes[stop - 1] == ')'.ord && (open = open_of(bytes, stop - 1, e))
          call_name(bytes, e, open) == MATCH && (arrow_before?(bytes, lo, b) || given_at(bytes, lo, b).nil?)
        end

        # Is the call around the value at `b` that ends at `k` what the `condition` asks for? Not in
        # `if(q=String(p.get("q")),log(q),q)`, a minifier's way to write three statements.
        private def self.decides?(bytes : Bytes, condition : Call, b : Int32, k : Int32) : Bool
          return false if given_at(bytes, condition.open + 1, b).try { |(at, _)| bytes[at] == '='.ord }
          while k < condition.close
            return false if bytes[k] == ','.ord
            k = bytes[k].in?('('.ord, '['.ord) ? close_of(bytes, k, condition.close) : k + 1
          end
          true
        end

        # Where the group ends that gives the value at [b, e) something to fall back to: `(next||"").startsWith("/")`.
        private def self.grouped_end(bytes : Bytes, lo : Int32, b : Int32, e : Int32, hi : Int32) : Int32?
          k = default_end(bytes, skip_space(bytes, e, hi), hi)
          k + 1 if k > e && k < hi && bytes[k] == ')'.ord && groups_only?(bytes, lo, b, k)
        end

        # `isLocal(next,true)&&…`, `!isLocal(next)`, `allowed.indexOf(next)<0`: is what the call gives tested? What a
        # call named for a check gives is tested later, `const ok=isLocal(next);if(ok)…`.
        class_getter checker : Regex { Utf8.tolerant(/\A(?:test\z|includes\z|indexOf\z|_*(?:is|has|check|verify)(?![a-z])|_*(?:valid|allow))/) }

        private def self.asked?(bytes : Bytes, lo : Int32, call : Call, hi : Int32) : Bool
          return true if JsScan.checker.matches?(Utf8.text(call_name(bytes, lo, call.open)))
          k, measured = member_end(bytes, call.close + 1, hi)
          return true if measured || tested_at?(bytes, k, hi)
          first = path_start(bytes, skip_space_back(bytes, call.open, lo), lo)
          first = skip_space_back(bytes, first, lo)
          first > lo && bytes[first - 1] == '!'.ord
        end

        # `next!==null`, `next.length`, `next&&`, `next)`. And `pair[0]===name`, which is not the value.
        class_getter only_there : Regex { Utf8.tolerant(/\A\s*(?:\[0\]\s*[!=]==?\s*[\w$]|(?:\[\d\]\s*)?[!=]==?\s*(?:null\b|undefined\b|void 0|""|''|``)|\??\.length\b|&&|\|\||\?(?!\.)|\)\s*(?:\z|[{;]|&&|\|\|))/) }
        THERE_WINDOW = 40
        TYPEOF       = "typeof".to_slice

        # `next.startsWith("/")&&…`, `next==="home"`, `next.match(/^\//)?`. Not `next.split("&")`.
        private def self.compared?(bytes : Bytes, e : Int32, hi : Int32) : Bool
          k, measured = member_end(bytes, e, hi)
          return true if measured
          k = skip_space(bytes, k, hi)
          return false unless k < hi
          case bytes[k]
          when '='.ord          then bytes[k + 1]? == '='.ord
          when '!'.ord          then bytes[k + 1]? == '='.ord
          when '<'.ord, '>'.ord then true
          when '&'.ord, '?'.ord then k > skip_space(bytes, e, hi) # a call was made on it
          else                       false
          end
        end

        # `next in allowed`
        private def self.within?(bytes : Bytes, e : Int32, hi : Int32) : Bool
          k = skip_space(bytes, e, hi)
          k > e && bytes[k, word_end(bytes, k, hi) - k].in?(IN, INSTANCEOF)
        end

        IN         = "in".to_slice
        INSTANCEOF = "instanceof".to_slice
      end
    end
  end
end
