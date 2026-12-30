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
          Whole # as the browser gives it, `location.hash`, or with text of the script's around it
          Part  # what the visitor chose, `location.hash.slice(1)`
          Query # `new URLSearchParams(location.search)`
          Link  # `new URL(location.href)`
        end

        # A value at [b, e) that comes from the source `label`.
        private record Trace, b : Int32, e : Int32, label : String, held : Held

        # The sources a link sets. The path is not one: a browser escapes it, and most scripts only look
        # for the page they are on there.
        FOLLOWED = {"location.hash", "location.search", "location.href", "document.URL", "document.documentURI", "document.location"}

        # Behind the label of a value that is taken out of its source already, for `steers?`.
        TAKEN = " value"

        # How often one variable is read, and how far behind it.
        MAX_USES  =     16
        NAME_SPAN =  4_000
        CALL_SPAN = 16_000

        # `sources` with the places that read a variable a source was kept in. `kept` is the script with its
        # strings.
        def self.with_names(code : String, kept : String, sources : SourceIndex) : SourceIndex
          return sources unless sources.any? { |(_, label)| FOLLOWED.includes?(label) }
          bytes = code.to_slice
          twin = Twin.new(bytes, kept.to_slice)
          found = {} of String => Array({Int32, Int32})
          budget = Budget.new
          sources.each do |(spans, label)|
            next unless FOLLOWED.includes?(label)
            spans.each do |(b, e)|
              break if budget.kept == 0
              next if word_before?(bytes, b, e, PATHNAME)
              follow(bytes, twin, Trace.new(b, e, label, Held::Whole), budget, found)
            end
          end
          return sources if found.empty?
          sources + found.map { |label, spans| {spans.uniq!.sort!, label} }
        end

        # What is left of what one script may cost. Real ones keep a handful of values and have tens of
        # functions that give one back.
        private class Budget
          property kept = 64
          property returns = 64
        end

        # Adds to `found` what reads the value `trace`, one name after the other.
        private def self.follow(bytes : Bytes, twin : Twin, trace : Trace, budget : Budget, found : Hash(String, Array({Int32, Int32}))) : Nil
          left = [trace]
          while (trace = left.shift?) && budget.kept > 0
            keeper = kept_under(bytes, twin, trace, budget) || next
            budget.kept -= 1
            each_reader(bytes, keeper, trace.label) do |use|
              label = use.held.part? ? "#{use.label}#{TAKEN}" : use.label
              (found[label] ||= [] of {Int32, Int32}) << {use.b, use.e} unless use.held.query? || use.held.link?
              left << use
            end
          end
        end

        # The variable, or the `function` when a call of it gives the value back, that holds something of the
        # source for the code from `from` on.
        private record Keeper, name : Bytes, from : Int32, held : Held, function : Bool do
          # Is it the value itself, and not what asks for one?
          def value? : Bool
            !function && (held.whole? || held.part?)
          end
        end

        # What the value `trace` is given to.
        private def self.kept_under(bytes : Bytes, twin : Twin?, trace : Trace, budget : Budget) : Keeper?
          lo, stop = statement_bounds(bytes, trace.b, trace.e)
          return if numbered?(bytes, twin, lo, trace.b)
          equals, around = given_at(bytes, lo, trace.b) || return
          start, k, held = path_start(bytes, trace.b, lo), trace.e, trace.held
          loop do
            k, held = members(bytes, twin, k, stop, held, trace.label) || return
            break unless open = around.shift?
            start, k, held = out_of(bytes, lo, open, start, k, stop, held) || return
          end
          held = alone(bytes, equals, start, k, stop, held) || return
          if bytes[equals] == '='.ord && bytes[equals + 1] != '>'.ord
            plain_name(bytes, lo, equals).try { |name| Keeper.new(name, k, held, false) }
          else
            return if (budget.returns -= 1) < 0
            given_back(bytes, equals, k).try { |(name, from)| Keeper.new(name, from, held, true) }
          end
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

        # What the members behind a value that ends at `k` make of it, and where they end. Nil for one that is
        # not known to give the value on.
        private def self.members(bytes : Bytes, twin : Twin?, k : Int32, hi : Int32, held : Held, label : String) : {Int32, Held}?
          loop do
            i = skip_space(bytes, k, hi)
            i += 1 if i + 1 < hi && bytes[i] == '?'.ord && bytes[i + 1] == '.'.ord
            return {k, held} unless i < hi
            case bytes[i]
            when '['.ord
              return unless held.part?
              k = close_of(bytes, i, hi)
            when '.'.ord
              k, held = member(bytes, twin, i, hi, held, label) || return
            else return {k, held}
            end
          end
        end

        private def self.member(bytes : Bytes, twin : Twin?, dot : Int32, hi : Int32, held : Held, label : String) : {Int32, Held}?
          start = skip_space(bytes, dot + 1, hi)
          stop = word_end(bytes, start, hi)
          name = bytes[start, stop - start]
          open = skip_space(bytes, stop, hi)
          return property(name, stop, held) unless open < hi && bytes[open] == '('.ord
          close = close_of(bytes, open, hi)
          case held
          in .query? then {close, Held::Part} if name.in?(GET, GET_ALL)
          in .link?  then nil
          in .part?  then {close, held} if PIECES.includes?(name) || cuts?(twin, name, open)
          in .whole?
            return {close, held} if COPIES.includes?(name)
            return ({close, Held::Part} if part_taken?(bytes, dot, hi)) if WHOLE_LINK.includes?(label)
            {close, Held::Part} if PIECES.includes?(name) || cuts?(twin, name, open)
          end
        end

        # `url.searchParams`, `url.hash`.
        private def self.property(name : Bytes, stop : Int32, held : Held) : {Int32, Held}?
          return unless held.link?
          case name
          when SEARCH_PARAMS then {stop, Held::Query}
          when HASH, SEARCH  then {stop, Held::Part}
          end
        end

        GET_ALL       = "getAll".to_slice
        SEARCH_PARAMS = "searchParams".to_slice
        HASH          = "hash".to_slice
        SEARCH        = "search".to_slice

        # Does the call of `name` at `open` only take the `#` or the `?` off, or put spaces back
        # (`.replace(/\+/g," ")`)? Any other replacement may be there to make the value harmless.
        class_getter cut : Regex { Utf8.tolerant(%r{\A\(\s*(?:/\^?(?:\\?[#?+]|\[[#?\\+]+\])/g?|["'][#?+]["'])\s*,}) }

        private def self.cuts?(twin : Twin?, name : Bytes, open : Int32) : Bool
          return false unless twin && name.in?(SEARCHES[0], SEARCHES[1])
          JsScan.cut.matches?(twin.text_at(open, MARKUP_WINDOW))
        end

        # What gives a text back as it is, or read as what it is.
        DECODES = {"decodeURIComponent", "decodeURI", "unescape", "String"}.map(&.to_slice)
        EXEC    = "exec".to_slice
        PARAMS  = "URLSearchParams".to_slice
        URL     = "URL".to_slice

        # The value at [start, k) out of the bracket at `open` around it: of a plain group, or of a call that is
        # known to give it on. Then where that starts and ends, and what it is.
        private def self.out_of(bytes : Bytes, lo : Int32, open : Int32, start : Int32, k : Int32, hi : Int32, held : Held) : {Int32, Int32, Held}?
          leads = skip_space(bytes, open + 1, hi) == start
          stop = skip_space_back(bytes, open, lo)
          first = word_start(bytes, stop, lo)
          close = close_of(bytes, open, hi)
          if first < stop && bytes[first, stop - first] != RETURN
            return unless leads || word_before?(bytes, open, start, NEW)
            made_of(bytes[first, stop - first], held).try { |made| {call_start(bytes, first, lo), close, made} }
          elsif leads && skip_space(bytes, k, hi) == close - 1 && (first < stop || !closes?(bytes, lo, stop))
            {open, close, held}
          end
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

        # What the function `name` makes of a value.
        private def self.made_of(name : Bytes, held : Held) : Held?
          return unless held.whole? || held.part?
          case name
          when PARAMS then Held::Query
          when URL    then Held::Link if held.whole?
          when EXEC   then Held::Part
          else             held if DECODES.includes?(name)
          end
        end

        # What the variable holds when the value at [start, k) is not all it is given: one of two
        # (`a||b`, `c?a:b`), or a piece of a longer text.
        private def self.alone(bytes : Bytes, equals : Int32, start : Int32, k : Int32, hi : Int32, held : Held) : Held?
          first = bytes[equals + 1] == '>'.ord ? equals + 2 : equals + 1
          front = skip_space_back(bytes, start, first)
          before = front == first ? '='.ord.to_u8 : bytes[front - 1]
          i = skip_space(bytes, k, hi)
          after = i < hi ? bytes[i] : ','.ord.to_u8
          return if after == '?'.ord && bytes[i + 1]? != '?'.ord # `x=location.hash?a:b`
          return unless FRONTS.includes?(before) && BEHINDS.includes?(after)
          return held unless TEXTS.includes?(before) || TEXTS.includes?(after)
          Held::Whole if held.whole? || held.part?
        end

        FRONTS  = "=?:|&+`".to_slice
        BEHINDS = ",:|?+)`".to_slice
        TEXTS   = "+`".to_slice # `"<b>"+q+"</b>"`, and the ends of a template

        # Yields what reads the variable `kept` in the code behind it, until something else is given to it or the
        # value is looked at. Of a function, each call of it.
        private def self.each_reader(bytes : Bytes, kept : Keeper, label : String, & : Trace ->) : Nil
          from = kept.from
          hi = {bytes.size, from + (kept.function ? CALL_SPAN : NAME_SPAN)}.min
          uses = 0
          each_named(bytes, kept.name, from, hi) do |b, e|
            next unless reads?(bytes, from, b, e, hi, kept.name)
            return if given_anew?(bytes, from, b, e, hi) || (uses += 1) > MAX_USES
            stop = kept.function ? call_end(bytes, e, hi) : e
            use = stop.try { |at| read_as(bytes, b, at, hi, kept.held, label) } || next
            return if kept.value? && looked_at?(bytes, b, e)
            yield use if use.held.part? || !requested?(bytes, b, e)
          end
        end

        # Yields each word `name` in [from, hi), while the block that `from` stands in is open.
        private def self.each_named(bytes : Bytes, name : Bytes, from : Int32, hi : Int32, & : Int32, Int32 ->) : Nil
          depth = 0
          i = from
          while i < hi
            c = bytes[i]
            if ident_char?(c.unsafe_chr)
              stop = word_end(bytes, i, hi)
              yield i, stop if bytes[i, stop - i] == name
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

        # Is the word at [b, e) the variable: no member, no key of an object, and no parameter of a function
        # of the same name?
        private def self.reads?(bytes : Bytes, from : Int32, b : Int32, e : Int32, hi : Int32, name : Bytes) : Bool
          front = skip_space_back(bytes, b, from)
          return false if front > from && bytes[front - 1] == '.'.ord && !(front > from + 2 && bytes[front - 2] == '.'.ord)
          k = skip_space(bytes, e, hi)
          return false if k < hi && bytes[k] == ':'.ord && front > from && bytes[front - 1].in?('{'.ord, ','.ord)
          !parameter?(bytes, from, b, k, hi) && declared_at(bytes, from, b, String.new(name)) == from
        end

        # `e=>`, `(e,t)=>`, `function(e){`
        private def self.parameter?(bytes : Bytes, from : Int32, b : Int32, k : Int32, hi : Int32) : Bool
          return true if arrow_head?(bytes, k, hi)
          lo = {b - HEAD_WINDOW, from}.max
          each_around(bytes, lo, b) do |i|
            return false unless bytes[i] == '('.ord
            k = skip_space(bytes, close_of(bytes, i, hi), hi)
            return arrow_head?(bytes, k, hi) || (k < hi && bytes[k] == '{'.ord && !call_kind(bytes, lo, i).try(&.condition?))
          end
          false
        end

        private def self.arrow_head?(bytes : Bytes, k : Int32, hi : Int32) : Bool
          k + 1 < hi && bytes[k] == '='.ord && bytes[k + 1] == '>'.ord
        end

        # Is the variable at [b, e) declared or given something else there?
        private def self.given_anew?(bytes : Bytes, from : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          k = skip_space(bytes, e, hi)
          return true if k < hi && bytes[k] == '='.ord && !bytes[k + 1]?.in?('='.ord, '>'.ord)
          DECLARATIONS.any? { |word| word_before?(bytes, from, b, word) }
        end

        # Where the call of the function whose name ends at `e` ends, or nil when it is none.
        private def self.call_end(bytes : Bytes, e : Int32, hi : Int32) : Int32?
          open = skip_space(bytes, e, hi)
          close_of(bytes, open, hi) if open < hi && bytes[open] == '('.ord
        end

        # What is read off the variable at [b, e), or nil for a part of an object that says nothing.
        private def self.read_as(bytes : Bytes, b : Int32, e : Int32, hi : Int32, held : Held, label : String) : Trace?
          return Trace.new(b, e, label, held) if held.whole? || held.part?
          i = skip_space(bytes, e, hi)
          return Trace.new(b, e, label, held) unless i < hi && bytes[i] == '.'.ord
          k, held = member(bytes, nil, i, hi, held, label) || return
          return Trace.new(b, k, label, held) unless held.query?
          i = skip_space(bytes, k, hi)
          return Trace.new(b, k, label, held) unless i < hi && bytes[i] == '.'.ord
          member(bytes, nil, i, hi, held, label).try { |(stop, part)| Trace.new(b, stop, label, part) }
        end

        # `$.get("/search?q="+q, …)`: what comes back is the server's.
        private def self.requested?(bytes : Bytes, b : Int32, e : Int32) : Bool
          lo, hi = statement_bounds(bytes, b, e)
          calls_in(bytes, lo, hi).any? { |call| call.kind.request? && call.holds?(b) }
        end

        # Does the script look at the value of the variable at [b, e): compare it with something, search it,
        # look it up, or ask a function about it? `if(next)` and `next!==null` only ask whether there is one.
        private def self.looked_at?(bytes : Bytes, b : Int32, e : Int32) : Bool
          lo, hi = statement_bounds(bytes, b, e)
          return false if JsScan.only_there.matches?(Utf8.text(bytes[e, {hi - e, THERE_WINDOW}.min])) || word_before?(bytes, lo, b, TYPEOF)
          calls = calls_in(bytes, lo, hi)
          around = calls.select(&.holds?(b))
          return true if around.any?(&.kind.url?) || lookup_key?(bytes, lo, b) || compared_before?(bytes, lo, b) || within?(bytes, e, hi)
          return compared?(bytes, e, hi) if around.all?(&.kind.condition?)
          around.any? { |call| call.kind.condition? || asked?(bytes, lo, call, hi) }
        end

        # `isLocal(next,true)&&…`, `!isLocal(next)`, `allowed.indexOf(next)<0`: is what the call gives tested?
        private def self.asked?(bytes : Bytes, lo : Int32, call : Call, hi : Int32) : Bool
          k, measured = member_end(bytes, call.close + 1, hi)
          return true if measured || tested_at?(bytes, k, hi)
          first = path_start(bytes, skip_space_back(bytes, call.open, lo), lo)
          first = skip_space_back(bytes, first, lo)
          first > lo && bytes[first - 1] == '!'.ord
        end

        # `next!==null`, `next.length`, `next&&`, `next)`. And `pair[0]===name`, which is not the value.
        class_getter only_there : Regex { Utf8.tolerant(/\A\s*(?:\[0\]\s*[!=]=|(?:\[\d\]\s*)?[!=]==?\s*(?:null\b|undefined\b|void 0|""|''|``)|\??\.length\b|&&|\|\||\?(?!\.)|\)\s*(?:\z|[{;]|&&|\|\|))/) }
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
