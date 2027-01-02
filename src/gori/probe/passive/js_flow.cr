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

        # Sinks that take the browser to another page, and with them all that take an address.
        PAGE_NAVIGATION = {NAV_ASSIGN, NAV_CALL, NAV_OPEN}
        ADDRESS_SINKS   = PAGE_NAVIGATION + {LINK, SCRIPT_SRC, FRAME_SRC, IMPORT, JQUERY_CALL}

        # Sinks that run their argument as code. `encodeURIComponent` leaves `'()*` alone, enough to
        # leave a single-quoted string and call something, so it is no defence there.
        CODE_SINKS = {"eval", "Function", TIMER, "jQuery.globalEval", HANDLER, SCRIPT_TEXT}

        # Sinks that use every argument. The others use the first alone
        # (`setTimeout(restore, 300, location.pathname)`).
        EVERY_ARGUMENT = {"insertAdjacentHTML", "document.write", "Function"}

        # The first source, in SOURCES order, whose value reaches the sink matched at [from, to), or
        # nil. The caller knows one is in the statement (`source_beside?`).
        private def self.source_reaching(code : String, twin : Twin?, sources : SourceIndex,
                                         from : Int32, to : Int32, sink : String) : String?
          bytes = code.to_slice
          sources = sources_for(sink, sources)
          lo, stop = statement_bounds(bytes, from, to)
          hi = value_end(bytes, to, stop, EVERY_ARGUMENT.includes?(sink))
          use = sink_use(sink)
          return nil if sink == TIMER && function?(bytes, sources, to, hi)
          opens = url_opening(twin, use, to)
          return nil if JsScan.own_host.matches?(opens)
          chosen = JsScan.fixed_base.match(opens).try { |m| to + m.byte_end(0) }
          before = calls_in(bytes, lo, from)
          named = shares_word?(bytes, lo, from, to, hi)
          given = [{to, hi, calls_in(bytes, to, hi), chosen || hi}]
          handed_in(bytes, lo, from, hi, stop).try { |(a, z)| given << {a, z, calls_in(bytes, a, z), z} }
          encoded = nil
          sources.each do |(spans, label)|
            reach = front_reach(bytes, twin, before, use, label, spans, lo, front_of(sink, label, lo, from), from, to, named ? hi : to)
            reach = {reach, value_reach(bytes, twin, sink, use, label, spans, given)}.max unless reach.yes?
            return label if reach.yes?
            encoded ||= label if reach.encoded?
          end
          encoded.try { |label| "#{label}#{ENCODED}" }
        end

        # How the best of the sources in [lo, limit), in front of the sink at `from`, comes to its value at [to, hi).
        private def self.front_reach(bytes : Bytes, twin : Twin?, calls : Array(Call), use : Use, label : String, spans : Array({Int32, Int32}),
                                     lo : Int32, limit : Int32, from : Int32, to : Int32, hi : Int32) : Reach
          best = Reach::No
          each_span_in(spans, lo, limit) do |b, e|
            passed = hands_on(bytes, twin, calls, use, label, lo, b, e, from, to, hi)
            next if passed.no?
            best = {best, {passed, reach(bytes, twin, calls, use, label, lo, b, e, from, carried: true)}.min}.max
            return best if best.yes?
          end
          best
        end

        # How the best of the sources in the values `given` to the sink arrives there. Each is where it starts and ends,
        # its calls, and where the part ends that counts.
        private def self.value_reach(bytes : Bytes, twin : Twin?, sink : String, use : Use, label : String, spans : Array({Int32, Int32}),
                                     given : Array({Int32, Int32, Array(Call), Int32})) : Reach
          best = Reach::No
          given.each do |(a, z, calls, limit)|
            each_span_in(spans, a, z) do |b, e|
              next if b >= limit || !heads?(bytes, twin, sink, label, a, b, e, z)
              best = {best, reach(bytes, twin, calls, use, label, a, b, e, z)}.max
              return best if best.yes?
            end
          end
          best
        end

        # Where the sources in front of the sink end: none count where the value has to begin with one, nor a string
        # there that only reads like a parameter (`case "price asc":el.innerHTML=low`).
        private def self.front_of(sink : String, label : String, lo : Int32, from : Int32) : Int32
          heads_only?(sink) || label == ANSWERED ? lo : from
        end

        private def self.sources_for(sink : String, sources : SourceIndex) : SourceIndex
          LINKED_ONLY.includes?(sink) ? sources.reject { |(_, label)| NOT_LINKED.includes?(label) } : sources
        end

        # What the URL of a navigation starts with, "" for any other sink.
        private def self.url_opening(twin : Twin?, use : Use, to : Int32) : String
          use.navigation? && twin ? twin.text_at(to, OWN_HOST_WINDOW) : ""
        end

        private def self.sink_use(sink : String) : Use
          return Use::Navigation if ADDRESS_SINKS.includes?(sink)
          CODE_SINKS.includes?(sink) ? Use::Code : Use::Markup
        end

        # How the source at [b, e) arrives, in a side of the statement that spans [lo, hi) and
        # holds `calls`. `carried` is one in front of the sink, which a name takes there.
        private def self.reach(bytes : Bytes, twin : Twin?, calls : Array(Call), use : Use, label : String,
                               lo : Int32, b : Int32, e : Int32, hi : Int32, *, carried = false) : Reach
          return Reach::No if judged?(bytes, calls, lo, b, e, hi) || lookup_key?(bytes, lo, b) || numbered?(bytes, twin, lo, b)
          return Reach::No if read_from_name?(label) && goes_elsewhere?(bytes, calls, use, label, lo, b)
          reach = cleaned(bytes, twin, calls, use, lo, b)
          return reach if reach.no?
          return in_markup(reach, bytes, twin, calls, label, lo, b, e, hi, carried) if use.markup?
          return reach unless use.navigation? && reach.yes?
          steers?(bytes, twin, calls, label, lo, b, e, hi) ? reach : Reach::No
        end

        private def self.in_markup(reach : Reach, bytes : Bytes, twin : Twin?, calls : Array(Call), label : String,
                                   lo : Int32, b : Int32, e : Int32, hi : Int32, carried : Bool) : Reach
          return Reach::No if no_markup?(bytes, twin, calls, label, lo, b, e, hi, carried)
          twin && shut_in?(twin, lo, b) ? kept_in(reach, bytes, twin, calls, label, b, e, hi) : reach
        end

        # Is what comes of the variable at `b` the answer of a server that was only asked about it:
        # `fetch("/find?q="+q).then(…)`, `await api.find(q)`? One that it names is another matter, `fetch(u)`.
        private def self.answered?(bytes : Bytes, calls : Array(Call), label : String, lo : Int32, b : Int32) : Bool
          calls.any? do |call|
            next false unless call.holds?(b)
            next !names_it?(label) || skip_space(bytes, call.open + 1, b) != b if call.kind.request?
            call.kind.plain? && (word_before?(bytes, lo, call_start(bytes, skip_space_back(bytes, call.open, lo), lo), WAITS[0]) ||
              member_name(bytes, call.close + 1).in?(ANSWERS)) && (!given?(label) || asks?(bytes, lo, call))
          end
        end

        # `await marked.parse(q)` waits for no server, as `await api.find(q)` and `await client.users.list(q)` do.
        private def self.asks?(bytes : Bytes, lo : Int32, call : Call) : Bool
          stop = skip_space_back(bytes, call.open, lo)
          start = path_start(bytes, stop, lo)
          stop - start <= ASKING_SPAN && JsScan.asking.matches?(Utf8.text(bytes[start, stop - start]))
        end

        ASKING_SPAN = 80
        class_getter asking : Regex do
          Utf8.tolerant(/(?:api|client|https?|axios|request|service|server|fetch)|(?:\A|\.)_?(?:get|load|find|search|query|post|put|send|call|list|lookup|ajax|submit|read)(?![a-z])/i)
        end

        # Is that the label of a name that holds just what was taken out of the source?
        private def self.names_it?(label : String) : Bool
          label.ends_with?(TAKEN) || given?(label)
        end

        private def self.given?(label : String) : Bool
          label.ends_with?(GIVEN) || label.ends_with?(QUERY)
        end

        private def self.goes_elsewhere?(bytes : Bytes, calls : Array(Call), use : Use, label : String, lo : Int32, b : Int32) : Bool
          (!use.request? && answered?(bytes, calls, label, lo, b)) || (!use.navigation? && !given?(label) && option?(bytes, calls, lo, b))
        end

        # Does a place with this label read what was taken out of its source before?
        private def self.read_from_name?(label : String) : Bool
          names_it?(label) || label.ends_with?(BUILT) || label.ends_with?(MIXED)
        end

        # Is the variable at `b` a further argument of a function that nothing is known of: `t("title",lang)`,
        # `renderNav(items,current)`? The first is what most give back.
        private def self.option?(bytes : Bytes, calls : Array(Call), lo : Int32, b : Int32) : Bool
          calls.any? do |call|
            call.kind.plain? && call.holds?(b) && call.comma.try(&.<(b)) && !JsScan.puts_together.matches?(Utf8.text(call_name(bytes, lo, call.open)))
          end
        end

        # What is left of a source that stands where only a `"` or a `<` gets out of (`shut_in?`). `encodeURIComponent`
        # leaves neither, and a browser writes both as `%22` and `%3C` in the path, and in the rest of an address too.
        # Whatever else takes the value may decode it: `getParam(location.href,"q")`, `.map(decodeURIComponent)`.
        private def self.kept_in(reach : Reach, bytes : Bytes, twin : Twin, calls : Array(Call), label : String, b : Int32, e : Int32, hi : Int32) : Reach
          around = calls.select(&.holds?(b))
          return around.last?.try(&.kind.encoder?) ? Reach::No : reach if reach.encoded?
          return reach if !WHOLE_URL.includes?(label) || !around.empty?
          # `.split("/").map(function(s){return decodeURIComponent(s)})` goes on behind the `{`, which ends a statement.
          window = JsScan.listed.matches?(twin.text_at(e, SIGN_WINDOW)) ? LINK_WINDOW : {hi - e, LINK_WINDOW}.min
          return reach if JsScan.decodes_again.matches?(twin.text_at(e, window)) || decoded_before?(bytes, twin, b, e)
          return Reach::No if word_before?(bytes, b, e, PATHNAME)
          addresses?(bytes, twin, b, e, hi) ? reach : Reach::Encoded
        end

        # Is the name at [b, e) one that the script keeps the decoded address in: `u=decodeURIComponent(location.href)`?
        private def self.decoded_before?(bytes : Bytes, twin : Twin, b : Int32, e : Int32) : Bool
          return false if bytes[b, e - b].includes?('.'.ord.to_u8)
          value = given_last(bytes, {b - NAME_SPAN, 0}.max, b, Utf8.text(bytes[b, e - b])) || return false
          JsScan.decoded.matches?(twin.text_at(value, MARKUP_WINDOW))
        end

        class_getter decoded : Regex { Utf8.tolerant(/\A\s*(?:[\w$.]+\(\s*)*(?:window\.)?(?:decodeURI(?:Component)?|unescape)\s*\(/) }

        # Is a part of the address what a `src` or a `href` begins with? `javascript:…` needs no `"`:
        # `'<iframe src="'+location.href.split("url=")[1]+'">'`.
        private def self.addresses?(bytes : Bytes, twin : Twin, b : Int32, e : Int32, hi : Int32) : Bool
          return false unless part_taken?(bytes, e, hi)
          from = {b - MARKUP_WINDOW, 0}.max
          JsScan.address_opens.matches?(twin.text_at(from, twin.kept_at(b) - twin.kept_at(from)))
        end

        class_getter address_opens : Regex { Utf8.tolerant(/(?<![\w\-])(?:src|href|action|data)\s*=\s*\\?"(?:["'`]\s*\+\s*|\$\{\s*)(?:[\w$]+\.)*\z/i) }

        class_getter listed : Regex { Utf8.tolerant(/\A\s*\.(?:split|match)\s*\([^()\n]{1,80}\)(?:\.\w+\([^(){}\n]{0,60}\))*\.(?:map|reduce|forEach)\s*\(/) }

        # Is the value at `b` put into the text of a page or an attribute in double quotes (`'<a href="'+u`), and not
        # one that runs?
        private def self.shut_in?(twin : Twin, lo : Int32, b : Int32) : Bool
          from = {lo, b - SHUT_IN_WINDOW}.max
          JsScan.shut_in.matches?(twin.text_at(from, twin.kept_at(b) - twin.kept_at(from)))
        end

        SHUT_IN_WINDOW = 400
        class_getter shut_in : Regex do
          # Not one that runs, by itself or for a framework (`ng-click`, `@click`), nor a `javascript:` address.
          attribute = /(?<![\w\-:@])(?!on|srcdoc|style|ng-|v-|x-)[\w:\-]{1,40}\s*=\s*(?!\\?"\s*javascript:)/i
          rest = /(?:[^"'`<>\\$]|\$(?!\{)|\$\{[^{}"'`<>]*+\})*+/
          # `'<img src="'+base+"qr?u="+u`
          taken = /(?:[\w$]++(?:\.[\w$]++)*+(?:\(\s*+|\s*+\+\s*+)|(?!["']\s*+(?i:javascript:))(?:"[^"'`<>\\$]*+"|'[^"'`<>\\$]*+')\s*+\+\s*+)*+(?:[\w$]++\.)*+/
          Utf8.tolerant(/(?:#{attribute}(?:\\"#{rest}"\s*+\+\s*+|"#{rest}(?:['`]\s*+\+\s*+|\$\{\s*+))|<\/?+(?!script|style)\w[^<>"'`]*+>#{rest}(?:["'`]\s*+\+\s*+|\$\{\s*+))#{taken}\z/)
        end

        class_getter puts_together : Regex { Utf8.tolerant(/\A(?:concat|\w{0,10}(?:format|printf|assign|replace))\z/i) }

        ANSWERS = {"then", "done", "success", "subscribe"}.map(&.to_slice)

        # The `name` of the `.name` at `k`.
        private def self.member_name(bytes : Bytes, k : Int32) : Bytes
          k = skip_space(bytes, k, bytes.size)
          return Bytes.empty unless bytes[k]? === '.'
          bytes[k + 1, word_end(bytes, k + 1, bytes.size) - k - 1]
        end

        # Is what the calls make of the source at [b, e) no markup of the visitor's?
        private def self.no_markup?(bytes : Bytes, twin : Twin?, calls : Array(Call), label : String,
                                    lo : Int32, b : Int32, e : Int32, hi : Int32, carried : Bool) : Bool
          calls.any? { |call| refreshes?(bytes, twin, calls, call, label, b, e, carried) } ||
            (!twin.nil? && unmarked?(bytes, twin, calls, lo, b, e, hi, carried))
        end

        # Does the request `call` ask for the page's own URL, the source at [b, e)? What comes back is the page (a
        # PJAX refresh). A part taken out of that URL is another matter, by the script's own `get(url,"next")` too.
        private def self.refreshes?(bytes : Bytes, twin : Twin?, calls : Array(Call), call : Call, label : String, b : Int32, e : Int32, carried : Bool) : Bool
          return false unless call.kind.request? && call.holds?(b) && WHOLE_URL.includes?(label)
          return false if twin && call.comma && takes_value?(bytes, twin, call, carried)
          !steers?(bytes, twin, calls.select { |inner| inner.open > call.open }, label, call.open + 1, b, e, call.close)
        end

        # Is the `get(` of `call`, which has a second argument, the script's own reader of a URL? jQuery's takes
        # data there, and what asks a server is waited for or `carried` on to a callback, unless the argument is a name.
        private def self.takes_value?(bytes : Bytes, twin : Twin, call : Call, carried : Bool) : Bool
          stop = skip_space_back(bytes, call.open, 0)
          indirect = stop > 0 && bytes[stop - 1] == ')'.ord # `(0,r.get)(…)`
          stop = indirect_name(bytes, 0, stop) || return false if indirect
          start = word_start(bytes, stop, 0)
          return false unless bytes[start, stop - start] == GET
          first = path_start(bytes, start, 0)
          return false if bytes[first, start - first].in?(JQUERY_GET[0], JQUERY_GET[1])
          first = bytes.rindex('('.ord.to_u8, first) || first if indirect
          return false if WAITS.any? { |word| word_before?(bytes, 0, first, word) }
          !carried || {call.open, call.comma || call.open}.any? { |at| JsScan.names_part.matches?(twin.text_at(at + 1, ARGUMENT)) }
        end

        class_getter names_part : Regex { Utf8.tolerant(/\A\s*+["'`](?!(?:html|json|text|xml|script)["'`])[\w\-.\[\]]++["'`]\s*+[,)]/) }
        ARGUMENT   = 80
        GET        = "get".to_slice
        JQUERY_GET = {"$.", "jQuery."}.map(&.to_slice)
        WAITS      = {"await", "yield"}.map(&.to_slice)

        # Is the source at `b` in what a unary `+` makes a number of: `+new URLSearchParams(location.search).get("page")`?
        private def self.numbered?(bytes : Bytes, twin : Twin?, lo : Int32, b : Int32) : Bool
          i = b
          loop do
            i = skip_space_back(bytes, path_start(bytes, i, lo), lo)
            i = skip_space_back(bytes, word_start(bytes, i, lo), lo) if word_before?(bytes, lo, i, NEW)
            return false unless i > lo
            return unary?(bytes, twin, lo, i - 1) if bytes[i - 1] == '+'.ord
            return false unless bytes[i - 1] == '('.ord
            i = skip_space_back(bytes, i - 1, lo)
          end
        end

        NEW = "new".to_slice

        # Has the `+` at `at` nothing on its left to add to?
        private def self.unary?(bytes : Bytes, twin : Twin?, lo : Int32, at : Int32) : Bool
          i = skip_space_back(bytes, at, lo)
          if twin && at - i > 1 # the `${` of a template is blank here
            k = skip_space_back(twin.kept, twin.kept_at(at), 0)
            return true if k > 1 && twin.kept[k - 2, 2] == PLACEHOLDER
          end
          return true if i == lo || word_before?(bytes, lo, i, RETURN)
          return i < at && bytes[i - 2] != '+'.ord if bytes[i - 1] == '+'.ord # `"a"+ +x`, not `x++ +y`
          UNARY_AFTER.includes?(bytes[i - 1])
        end

        PLACEHOLDER = "${".to_slice
        UNARY_AFTER = "([{,;=:?&|!<>-*%^~".to_slice

        # Has the chain of calls behind the source at [b, e) taken every tag out of it: `.replace(/</g,"&lt;")`, or
        # `.replace(/[^\w-]/g,"")`? In a tag that is still open in front of it the quotes have to go too.
        private def self.unmarked?(bytes : Bytes, twin : Twin, calls : Array(Call), lo : Int32, b : Int32, e : Int32, hi : Int32,
                                   carried : Bool) : Bool
          marks = Marks.new(twin, lo, b, carried)
          gone = nil
          each_link(bytes, e, hi) do |name, open, close|
            if gone
              return false if JsScan.decodes_again.matches?(twin.text_at(open, {close - open, LINK_WINDOW}.min))
            elsif name.in?(SEARCHES[0], SEARCHES[1]) && marks.gone?(open + 1, all: name == SEARCHES[1])
              gone = close
            end
          end
          return false unless gone
          calls.none? { |call| call.holds?(b) && call.close >= gone && decodes?(bytes, lo, call) }
        end

        # Yields the calls chained to the value that ends at `e`, as the name, the `(` and what follows the `)`.
        private def self.each_link(bytes : Bytes, e : Int32, hi : Int32, & : Bytes, Int32, Int32 ->) : Nil
          k = e
          while (k = link_at(bytes, k, hi)) < hi
            case bytes[k]
            when ')'.ord then k += 1
            when '['.ord then k = close_of(bytes, k, hi)
            when '.'.ord
              start = skip_space(bytes, k + 1, hi)
              stop = word_end(bytes, start, hi)
              open = skip_space(bytes, stop, hi)
              next k = stop unless open < hi && bytes[open] == '('.ord
              k = close_of(bytes, open, hi)
              yield bytes[start, stop - start], open, k
            else return
            end
          end
        end

        # What gives back, behind a replacement, the tag it took apart: `.map(decodeURIComponent)`,
        # `.replace(/&lt;/g,"<")` (whose `;` ends the statement here).
        class_getter decodes_again : Regex { Utf8.tolerant(/\b(?:decodeURI|unescape|fromCharCode|atob)|,\s*+["'`]<["'`]|\/&lt/) }
        LINK_WINDOW = 200
        DECODERS    = {"atob", "parse"}.map(&.to_slice)

        # `atob(…)` and `JSON.parse(…)` too, what they take was no markup yet.
        private def self.decodes?(bytes : Bytes, lo : Int32, call : Call) : Bool
          stop = skip_space_back(bytes, call.open, lo)
          start = word_start(bytes, stop, lo)
          call.kind.decoder? || bytes[start, stop - start].in?(DECODERS[0], DECODERS[1])
        end

        # Where the next `.name`, `[…]` or `)` behind `k` stands.
        private def self.link_at(bytes : Bytes, k : Int32, hi : Int32) : Int32
          k = default_end(bytes, skip_space(bytes, k, hi), hi)
          k + 1 < hi && bytes[k] == '?'.ord && bytes[k + 1] == '.'.ord ? k + 1 : k
        end

        # What can open a tag or end a value in one, less what a chain of replacements takes out of the source at `b`.
        private class Marks
          # Whether quotes matter: the value stands in a tag, or a name takes it to who knows where.
          @quoted : Bool?
          # Nothing but words helps in front of a URL or where no quote holds the value.
          @bare = false

          def initialize(@twin : Twin, @lo : Int32, @b : Int32, @carried : Bool)
            @kept = ['<', '"', '\'']
          end

          # Is all of it gone that matters, once the replacement whose arguments start at `at` is made too? One
          # that looks for a string takes the first alone, unless it takes `all`.
          def gone?(at : Int32, *, all : Bool) : Bool
            quoted = @quoted
            quoted = @quoted = look_in_front if quoted.nil?
            what = @twin.text_at(at, PATTERN_WINDOW)
            return true if JsScan.all_but.matches?(what)
            @kept.reject! { |char| JsScan.taken_out?(what, char, all) }
            return false if @bare
            quoted ? @kept.empty? : !@kept.includes?('<')
          end

          private def look_in_front : Bool
            return true if @carried
            from = {@b - TAG_WINDOW, @lo}.max
            text = @twin.strings_in(from, @b).rstrip.rchop("${")
            return @bare = true if JsScan.in_script.matches?(text)
            return false unless tag = JsScan.tag_open.match(text)
            @bare = bare?(tag[0])
            true
          end

          # Does the open tag `tag` end where a value needs no quote to do harm: in none, at the start of a
          # URL, or in an event handler?
          private def bare?(tag : String) : Bool
            opened = quote = nil
            tag.each_char_with_index do |char, i|
              next unless char.in?('"', '\'') && (quote.nil? || quote == char)
              quote, opened = quote ? {nil, nil} : {char, i}
            end
            return true unless opened
            name = JsScan.attribute.match(tag[0, opened]).try(&.[1].downcase) || return true
            name.starts_with?("on") || name == "srcdoc" || (URL_ATTRIBUTES.includes?(name) && tag[opened + 1..].blank?)
          end
        end

        TAG_WINDOW     = 300
        PATTERN_WINDOW =  80
        URL_ATTRIBUTES = {"src", "href", "action", "formaction", "data"}
        class_getter tag_open : Regex { Utf8.tolerant(/<(?:[A-Za-z][^<>]*)?\z/) }
        class_getter in_script : Regex { Utf8.tolerant(/<script\b[^<>]*>(?!.*<\\?\/script)/mi) }
        class_getter attribute : Regex { Utf8.tolerant(/([\w:\-]+)\s*=\s*\\?\z/) }

        # Does a `.replace(` with these arguments leave no `char`: `/[&<>]/g`, `/</g`, `"<"` of `.replaceAll(`, or
        # `/[^\w-]/g`, which leaves nothing but what it names?
        def self.taken_out?(what : String, char : Char, all : Bool) : Bool
          m = JsScan.each_of.match(what) || return false
          (m[1]? || m[2]? || (all ? m[3] : "")).includes?(char)
        end

        class_getter all_but : Regex { Utf8.tolerant(%r{\A\s*/(?:\\[WD]|\[\^(?:\\[wds]|a-z|A-Z|0-9|\\?[ _.,:@+\-])++\])[+*]?/[a-z]*g[a-z]*\s*,}) }
        class_getter each_of : Regex { Utf8.tolerant(%r{\A\s*(?:/\[(?!\^)((?:[^\]\\]|\\.)*+)\]\+?/[a-z]*g[a-z]*|/((?:[^/\\\[\](){}.*+?|^$]\|)*+[^/\\\[\](){}.*+?|^$])/[a-z]*g[a-z]*|["'`](.)["'`])\s*,}) }

        # What the calls around the source leave of it. Innermost first: `decodeURIComponent(
        # escape(…))` gives back what `escape` took.
        private def self.cleaned(bytes : Bytes, twin : Twin?, calls : Array(Call), use : Use, lo : Int32, b : Int32) : Reach
          reach = Reach::Yes
          calls.each do |call|
            next unless call.holds?(b)
            return Reach::No if keeps?(bytes, call, lo, b)
            case call.kind
            when .plain?   then reach = Reach::No if made_safe?(bytes, twin, call, use, lo, b)
            when .decoder? then reach = Reach::Yes
            when .markup?  then reach = Reach::No if use.markup?
            when .encoder? then reach = percent_encoded(reach, use)
            end
          end
          reach
        end

        # Does the call give back nothing of its argument at `b`?
        private def self.keeps?(bytes : Bytes, call : Call, lo : Int32, b : Int32) : Bool
          case call.kind
          when .number?, .lookup? then true
          when .plain?            then FINDERS.includes?(call_name(bytes, lo, call.open))
          when .search?           then searched_for?(bytes, call, b)
          when .url?
            # `new URL("/me", location.href)`: only the base. An empty first argument keeps its query.
            !!call.comma.try { |comma| b > comma && comma - call.open != EMPTY_STRING + 1 }
          else false
          end
        end

        EMPTY_STRING = 2 # `""`

        # What only takes its argument for what to look for, `$("#tpl").find(location.hash)`.
        FINDERS = {"find", "filter", "closest", "children", "parents", "siblings", "not"}.map(&.to_slice)

        # Is the call one that an app names for what it does to a value (`stripTags(q)`, `getSafeRedirect(next)`), or
        # one that only looks for an element with it, `$("#"+id)`?
        class_getter escaper : Regex { Utf8.tolerant(/\A_*(?:(?:esc(?:ape)?|enc(?:ode)?|strip|clean|remove)_?(?:html|tags?\b|entit|xss|markup)|(?:html|xss)_?(?:esc|enc|clean|strip|filter)|saniti[sz]e|purif)/i) }
        class_getter vetted : Regex { Utf8.tolerant(/\A(?!\w*(?:unsafe|decod|parse|json|base64|b64|param|query))\w*(?:safe|saniti[sz]e|whitelist|allowlist)/i) }

        private def self.made_safe?(bytes : Bytes, twin : Twin?, call : Call, use : Use, lo : Int32, b : Int32) : Bool
          name = call_name(bytes, lo, call.open)
          return JsScan.selector.matches?(twin.text_at(call.open + 1, MARKUP_WINDOW)) if twin && name.in?(JQUERY, DOLLAR)
          return false if name.size > 40
          (use.markup? && JsScan.escaper.matches?(Utf8.text(name))) || (use.navigation? && JsScan.vetted.matches?(Utf8.text(name)))
        end

        DOLLAR = "$".to_slice
        # A string that jQuery takes for what to look for, and not for markup.
        class_getter selector : Regex { Utf8.tolerant(/\A\s*["'`]\s*+[^<"'`$\s]/) }

        # The last name of what the `(` at `open` calls.
        private def self.call_name(bytes : Bytes, lo : Int32, open : Int32) : Bytes
          stop = skip_space_back(bytes, open, lo)
          return Bytes.empty unless stop > lo
          stop = indirect_name(bytes, lo, stop) || stop
          start = word_start(bytes, stop, lo)
          bytes[start, stop - start]
        end

        # Is the source at `b` in the first argument of a `.replace(` or a `.split(`? A regex there holds no
        # source, and brackets of its own. `S.replace(text, "#", "")` is some library's, and takes the text.
        private def self.searched_for?(bytes : Bytes, call : Call, b : Int32) : Bool
          return false if call.comma.try { |comma| comma < b } || call.commas > 1
          bytes[skip_space(bytes, call.open + 1, b)] != '/'.ord
        end

        # `routes[location.pathname]`: the source only picks one of the values the app wrote.
        private def self.lookup_key?(bytes : Bytes, lo : Int32, b : Int32) : Bool
          each_around(bytes, lo, b) do |i|
            next unless bytes[i] == '['.ord
            stop = skip_space_back(bytes, i, lo)
            return true if stop > lo && (bytes[stop - 1].in?(')'.ord, ']'.ord) || ident_char?(bytes[stop - 1].unsafe_chr))
          end
          false
        end

        # A function written in place, and whether it takes the answer of a request:
        # `.then(e=>`, `.done(function(e){`, `success:function(e){`. The groups are that, and its
        # first parameter (of a function, then of an arrow).
        class_getter callback : Regex { Utf8.tolerant(/((?:\.(?:then|done|success|always|subscribe)\s*+\(|\b(?:success|complete)\s*+:)\s*+\(?\s*+)?(?:async\b\s*+)?(?:function\b[^()]{0,80}\(\s*+([\w$]++)|\(?\s*+(?<![\w$])([\w$]++)\s*+(?:,[^()=]{0,80})?\)?\s*+=>)/) }
        CALLBACK_WINDOW = 400
        # `e.data` read back to its callback, per script. The rest stay sources.
        MAX_CALLBACKS = 256

        # A script's source index while its sinks are judged. An `e.data` that a request answers with, or
        # that a message handler reads from a sender it has checked (`trusted`), is
        # taken out only once some `e.data` has reached a sink, which few scripts come to.
        class LiveSources
          getter index : SourceIndex

          def initialize(@code : String, @index : SourceIndex, @trusted : TrustedSpans? = nil)
            @settled = false
          end

          # Is `$` jQuery in this script? Asked once: a hostile one has hundreds of `$(location.hash)`.
          getter? dollar : Bool { JsScan.dollar_used.matches?(@code) && !JsScan.dollar_made.matches?(@code) }

          # The source the block finds in the index, asked again when it was such an `e.data`.
          def find(& : SourceIndex -> String?) : String?
            found = nil
            loop do
              found = yield @index
              break if @settled || found != MESSAGE_DATA
              @settled = true
              @index = JsScan.without_known(@code, @index, @trusted.try(&.call) || [] of {Int32, Int32})
            end
            found
          end
        end

        # Finds the code of the message handlers that runs only for a sender they know.
        alias TrustedSpans = -> Array({Int32, Int32})

        # `index` without the `e.data` that a request answers with or that lies in one of `trusted`.
        def self.without_known(code : String, index : SourceIndex, trusted : Array({Int32, Int32})) : SourceIndex
          at = index.index { |(_, label)| label == MESSAGE_DATA } || return index
          left = index.dup
          spans = index[at][0]
          read = 0
          spans = spans.reject do |(b, _)|
            next true if trusted.any? { |(from, to)| from <= b < to }
            (read += 1) <= MAX_CALLBACKS && (response?(code.to_slice, b) || renamed?(code.to_slice, b))
          end
          spans.empty? ? left.delete_at(at) : (left[at] = {spans, MESSAGE_DATA})
          left
        end

        # Is the `e.data` at `b` the body of a response? `axios.get(u).then(e=>…e.data…)`, in a script
        # that also listens for messages. The callback must still be open there: a message handler
        # often sends a request of its own first, whose callback has an `e` too.
        private def self.response?(bytes : Bytes, b : Int32) : Bool
          name = bytes[b, word_end(bytes, b, bytes.size) - b]
          from = {b - CALLBACK_WINDOW, 0}.max
          response = false
          Utf8.text(bytes[from, b - from]).scan(JsScan.callback) do |m|
            next unless (m[2]? || m[3]?).try(&.to_slice) == name
            at = from + m.byte_end(0)
            at = bytes.index('{'.ord.to_u8, at) || next if m[2]? # still in the parameters
            next unless at < b < handler_end(bytes, at)
            response = !m[1]?.nil? && !awaits_message?(bytes, from + m.byte_begin(0), from)
          end
          response
        end

        # `var e=t.retJson,n=e.ret;…e.data.url`: is `e` there a member of the script's own that has nothing
        # to do with an event?
        # Only a name that a minifier gives: `msg` is one its author chose for what it holds.
        class_getter own_value : Regex { Utf8.tolerant(/\b(?:var|let|const)\s++([\w$]{1,2}+)\s*+=(?!=)\s*+(?:this\b|(?![\w$.]*(?i:e?vent|evt|data|detail|messag|msg|payload))[\w$]++(?:\.[\w$]++)++)\s*+[,;]/) }
        # An event has its `data` from the sender; one that is given to it makes it another object
        # (`e.data=e.data||{};t.open("GET",u(e.url,e.data))`).
        class_getter data_given : Regex { Utf8.tolerant(/(?<![\w$.])(?!(?:msg|message|evt?|event)\.)([\w$]++)\.data\s*+=(?!=)(?!\s*+(?:\1\.originalEvent\b|[\w$]++\.data\s*+[;,)}]|(?!\1\.data\s*+(?:\|\||\?))[^;,{}]{0,80}?(?<![\w$.])\1\.data\b))/) }
        # A function that is given a message, up to its body: `w.onmessage=function(e){`,
        # `ws.addEventListener("message",e=>{`. The group is what the message comes to.
        class_getter message_callback : Regex { Utf8.tolerant(/(?:(?<![\w$.])((?:[\w$]++\.){0,6})(?:onmessage\s*+=|addEventListener\s*+\(\s*+["'`] {7}["'`]\s*+,)|["'`] {7}["'`]\s*+,)\s*+\(?\s*+(?:async\b\s*+)?(?:function\b[^(){}]{0,80}\([^()]{0,80}\)|\(?[\w$,\s]{1,80}\)?\s*=>)\s*\z/) }
        # What sends one that the page made for itself.
        class_getter channel_made : Regex { Utf8.tolerant(/\A\s*+new\s++(?:(?:window|self|globalThis)\.)?(?:(?:Shared)?Worker|WebSocket|BroadcastChannel|MessageChannel|EventSource)\b/) }
        class_getter channel_name : Regex { /(?:\A|[._$])(?:ws|sse|\w*(?:socket|worker|channel|event_?source))\z/i }
        CALLBACK_HEAD = 240

        private def self.renamed?(bytes : Bytes, b : Int32) : Bool
          name = bytes[b, word_end(bytes, b, bytes.size) - b]
          from = {b - CALLBACK_WINDOW, 0}.max
          near = Utf8.text(bytes[from, {b + name.size + 8, bytes.size}.min - from])
          callback = callback_head(bytes, from, b, String.new(name))
          {JsScan.own_value, callback ? nil : JsScan.data_given}.each do |pattern|
            next unless pattern
            near.scan(pattern) do |m|
              next unless m[1].to_slice == name
              at = from + m.byte_begin(0)
              return true if at == b
              # A function between the two that takes an `e` has its own.
              return true unless at > b || block_left?(bytes, at, b) || declared_at(bytes, at, b, m[1]) > at
            end
          end
          callback ? own_channel?(bytes, *callback) : false
        end

        # Where the function starts that is given a message and calls it `name` around `b`, and what the message
        # comes to: "" for a call that does not say.
        private def self.callback_head(bytes : Bytes, from : Int32, b : Int32, name : String) : {Int32, String}?
          open = declared_at(bytes, from, b, name)
          return unless open > from
          start = {open - CALLBACK_HEAD, 0}.max
          open += 1 if bytes[open] == '>'.ord
          return unless m = JsScan.message_callback.match(Utf8.text(bytes[start, open - start]))
          {start + m.byte_begin(0), m[1]?.try(&.rchop('.')) || ""}
        end

        # Is what a message comes to at `at` a worker, a socket or a channel that the page made, `w=new Worker(u)`, or is called one?
        # Its sender is then the page's own choice. A window may have any name.
        private def self.own_channel?(bytes : Bytes, at : Int32, receiver : String) : Bool
          receiver = receiver.rchop(".port1").rchop(".port2").rchop(".port")
          return false if receiver.empty?
          return true if JsScan.channel_name.matches?(receiver)
          value = given_last(bytes, {at - NAMED_BEFORE, 0}.max, at, receiver) || return false
          JsScan.channel_made.matches?(Utf8.text(bytes[value, {CHANNEL_MADE, bytes.size - value}.min]))
        end

        CHANNEL_MADE = 60

        # Where the innermost function around `pos` with a parameter `name` begins its body, looking
        # back to `from`, or `from` itself. A minifier calls every first parameter `e`, so the same
        # name in two functions is two objects.
        def self.declared_at(code : Bytes, from : Int32, pos : Int32, name : String) : Int32
          depth = 0
          ended = false # an arrow met now ended in front of `pos`: a `,` or a `;` follows it, or its `}`
          i = pos
          while (i -= 1) > from
            case code[i]
            when ')'.ord, ']'.ord, '}'.ord then depth += 1
            when ','.ord, ';'.ord          then ended ||= depth == 0
            when '('.ord, '['.ord, '{'.ord
              if depth > 0
                depth -= 1
                i = arrow_head(code, i, from) if depth == 0
              else
                return i if body_with?(code, from, i, name)
                ended = false
              end
            when '>'.ord
              return i if depth == 0 && !ended && body_with?(code, from, i, name)
            end
          end
          from
        end

        # Does the code around `at` call the window `name`: `$window`, `w=window`, or the parameter of a function
        # that is called with it, `!function(w,d){…}(window,document)`? A socket or a worker has a short name
        # as well, so any other name is none. A member is told by all of its name, `this.win`.
        def self.window_named?(live : Bytes, at : Int32, name : String) : Bool
          return true if name == "$window" || name.ends_with?(".$window")
          from = {at - NAMED_BEFORE, 0}.max
          owner = name.includes?('.') ? from : declared_at(live, from, at, name)
          return given_window?(live, owner, name) if owner > from
          given_last(live, from, at, name).try { |value| JsScan.window_kept.matches?(Utf8.text(live[value, {WINDOW_KEPT, live.size - value}.min])) } || false
        end

        class_getter window_kept : Regex { Utf8.tolerant(/\A\s*+window(?:\s*+[,;)}]|[ \t]*+\r?\n(?!\s*+[.(\[]))/) }
        WINDOW_KEPT = 40

        # Where the value starts that `name` was given last in front of `at`, in a block still open there. In
        # another function the same name is another object, but `this.win` is what the constructor made it.
        private def self.given_last(live : Bytes, from : Int32, at : Int32, name : String) : Int32?
          depth = 0
          member = name.starts_with?("this.")
          i = at
          while (i -= 1) > from
            case live[i]
            when '}'.ord then depth += 1 unless member
            when '{'.ord then depth -= 1 if depth > 0
            when '='.ord
              return i + 1 if depth == 0 && assigns_to?(live, from, i, name)
            end
          end
        end

        # Is the `=` at `at` an assignment to `name`, all of it?
        private def self.assigns_to?(live : Bytes, from : Int32, at : Int32, name : String) : Bool
          return false if live[at + 1]?.in?('='.ord, '>'.ord) || live[at - 1].in?('='.ord, '!'.ord, '<'.ord, '>'.ord)
          stop = skip_space_back(live, at, from)
          start = path_start(live, stop, from)
          live[start, stop - start] == name.to_slice
        end

        NAMED_BEFORE =  8_000
        CALL_BEHIND  = 64_000

        # Is `window` what the function whose body begins at `owner` is called with, at once, for `name`?
        private def self.given_window?(live : Bytes, owner : Int32, name : String) : Bool
          # `(w)=>{`, whose owner is the `>`.
          open = live[owner] == '{'.ord ? owner : skip_space(live, owner + 1, live.size)
          return false unless live[open]? === '{'
          head = Utf8.text(live[{owner - HEAD_WINDOW, 0}.max..owner]).rchop.rstrip.rchop("=>").rchop('=').rstrip
          return false unless place = JsScan.parameters.match(head).try { |m| (m[2]? || m[3]).split(',').index { |word| word.strip == name } }
          i = handler_end(live, open, CALL_BEHIND)
          return false unless live[i]? === '}'
          i = skip_space(live, i + 1, live.size)
          i = skip_space(live, i + 1, live.size) if live[i]? === ')'
          return false unless live[i]? === '('
          given = Utf8.text(live[i + 1, {HEAD_WINDOW, live.size - i - 1}.min]).partition(')')[0]
          given.split(',')[place]?.try(&.strip) == "window"
        end

        # Is `at` in the function whose body begins at `owner`, as `declared_at` gives it?
        def self.inside?(code : Bytes, owner : Int32, at : Int32) : Bool
          return false if at < owner
          code[owner] == '{'.ord ? !block_left?(code, owner + 1, at) : at < handler_end(code, owner + 1, at - owner)
        end

        # Does the body of a function with a parameter `name` begin at `at`, a `{` or the end of a `=>`?
        private def self.body_with?(code : Bytes, from : Int32, at : Int32, name : String) : Bool
          case code[at]
          when '{'.ord then takes?(code, from, at, name)
          when '>'.ord then code[at - 1] == '='.ord && takes?(code, from, at - 1, name)
          else              false
          end
        end

        # Where the `=>` in front of the opener at `at` starts, if it is an arrow's `{`, or `at`.
        private def self.arrow_head(code : Bytes, at : Int32, from : Int32) : Int32
          return at unless code[at] == '{'.ord
          stop = skip_space_back(code, at, from)
          stop - 2 > from && code[stop - 1] == '>'.ord && code[stop - 2] == '='.ord ? stop - 2 : at
        end

        # Does the function head that ends at `at` have a parameter `name`: `function(e,t)`, `(e,t)=>`,
        # `e=>`? Not an `if (e)`.
        private def self.takes?(code : Bytes, from : Int32, at : Int32, name : String) : Bool
          stop = at
          while stop > from && code[stop - 1].unsafe_chr.ascii_whitespace?
            stop -= 1
          end
          return false unless stop > from && (code[stop - 1] == ')'.ord || ident_char?(code[stop - 1].unsafe_chr))
          head = Utf8.text(code[{stop - HEAD_WINDOW, from}.max...stop])
          m = JsScan.parameters.match(head)
          return false if m.nil? || m[1]?.in?("if", "for", "while", "switch")
          binds?((m[2]? || m[3]).to_slice, name.to_slice)
        end

        # Is `name` one of the variables that the parameters `head` make: `e,t`, `{id,html:t}`, `[key,t]`, `t=1`, `...t`?
        private def self.binds?(head : Bytes, name : Bytes) : Bool
          i = 0
          while i < head.size
            stop = word_end(head, i, head.size)
            if stop - i == name.size && head[i, stop - i] == name
              front = skip_space_back(head, i, 0)
              k = skip_space(head, stop, head.size)
              return true if (front == 0 || BOUND_BEHIND.includes?(head[front - 1])) && (k == head.size || BOUND_BEFORE.includes?(head[k]))
            end
            i = stop + 1
          end
          false
        end

        BOUND_BEHIND = ",{[:.".to_slice
        BOUND_BEFORE = ",}]=".to_slice

        HEAD_WINDOW = 200
        # With a call among the defaults, `(e,t=now())`.
        class_getter parameters : Regex { Utf8.tolerant(/([\w$]*+)\s*+\(((?:[^()]|\([^()]*+\))*+)\)\z|([\w$]++)\z/) }

        # `new Promise(r=>addEventListener("message",r)).then(e=>…)`: is the call that the `.then` at
        # `at` follows one that waits for a message?
        private def self.awaits_message?(bytes : Bytes, at : Int32, from : Int32) : Bool
          return false unless bytes[at] == '.'.ord
          depth = 0
          i = at
          while (i -= 1) >= from
            case bytes[i]
            when ')'.ord then depth += 1
            when '('.ord then break if (depth -= 1) <= 0
            end
          end
          i = {i, from}.max
          !AsciiBytes.index_ci(bytes[i, at - i], ADD_LISTENER).nil?
        end

        ADD_LISTENER = "addeventlistener".to_slice

        private def self.percent_encoded(reach : Reach, use : Use) : Reach
          return Reach::No if use.navigation? || use.request?
          use.markup? && reach.yes? ? Reach::Encoded : reach
        end

        # What a navigation URL opens with when the app chose its host: a path, a query or a
        # relative file on its own, a whole origin, or a scheme that opens another program. Not a
        # lone `"/"`, which `/evil.test` turns into another host, nor a literal that is only compared
        # (`"/login"===location.pathname?next:"/"`).
        # The page's own path does it too, with a query behind it.
        # So does its own origin, with a path or a query behind it (`location.origin+"/a?q="+x`), and the
        # scheme put back in front of the rest of its own URL (`"https://"+location.href.split("//")[1]`),
        # and one segment of its own path (`"/"+location.pathname.split("/")[1]+"/login"`), which holds no
        # slash.
        class_getter own_host : Regex do
          Utf8.tolerant(%r{\A\s*(?!(["'`])[^"'`]*\1\s*[!=]==?)["'`](?:/[^/\\"'`$\s]|[\w%~.\-]*[?#]|[\w%~.\-]+/|(?:https?:)?//[^/\\"'`$\s?#]+[/?#]|(?:mailto|tel|sms|whatsapp|tg):|#{JsScan.own_path}\}[?#])|\A\s*(["'`])\2\s*\.concat\(\s*#{JsScan.own_path}\s*,\s*["'`][?#]|\A\s*#{JsScan.own_path}\s*\+\s*(?:["'`][?#]|(?:[\w$]+\??\.)*location\??\.(?:search|hash)\s*\.replace\s*\()|\A\s*(?:["'`]{2}\s*\.concat\(\s*|["'`]\$\{\s*)?#{JsScan.site_origin}\s*(?:\}|[+,])\s*(?:["'`]?[/?#]|(?:[\w$]+\??\.)*location\??\.pathname)|\A\s*["'`]https?:(?://)?(?:["'`]\s*\+\s*|\$\{\s*)(?:[\w$]+\.)*location\.href\s*\.split\(\s*["'`](?:(?:https?)?:(?://)?|//)["'`]\s*\)\s*\[\s*1\s*\]|\A\s*["'`]/(?:["'`]\s*\+\s*|\$\{\s*)(?:[\w$]+\.)*location\.pathname\s*\.split\(\s*["'`]/["'`]\s*\)\s*\[\s*\d\s*\]\s*(?:\}|\+\s*["'`])/})
        end

        # The same behind a base the app keeps under a name: `e+"/login?next="+x`, `${n.apiUrl}/oauth?state=${x}`.
        # Even an empty one leaves the page on a path or a query the app wrote. The name itself may hold
        # the page's value, so this speaks only for what stands behind the literal.
        class_getter fixed_base : Regex do
          base = %q((?:[\w$]++\??\.)*+[\w$]++)
          Utf8.tolerant(%r{\A\s*+(?:#{base}\s*+\+\s*+(["'`])|`\$\{\s*+#{base}\s*+\}|(["'`])\2\s*+\.concat\(\s*+#{base}\s*+,\s*+(["'`]))(?:/[^/\\"'`$\s]|[^"'`$\\]*?[?#])[^"'`$]*+(?:\1\s*+\+|\3\s*+\)?\s*+[,.]|\$\{)})
        end

        class_getter site_origin : Regex { %r{(?:["'`]//["'`]\s*\+\s*)?(?:[\w$]+\??\.)*location\??\.(?:origin|protocol\s*\+\s*["'`]//["'`]\s*\+\s*(?:[\w$]+\??\.)*location\??\.host(?:name)?|host)\b} }

        class_getter own_path : Regex { /(?:\$\{)?(?:[\w$]+\??\.)*location\??\.pathname/ }
        OWN_HOST_WINDOW = 120

        # What takes an attacker-chosen part out of a whole URL. Not `.split(…)[0]` or `.slice(0,-1)`, nor
        # the `.substring(location.protocol.length)` and `.slice(4)` of an http→https redirect, nor what leaves the path.
        class_getter url_part : Regex do
          # `.match(/^([^?]*)/)[1]` is what it begins with, and behind the third `/` stands its path. The strings are
          # blank here.
          front = /\s*\/(?:(?:\^\((?!\?)|\((?:\.[*+]|https?))[^\n]{0,60}?\/\w*\s*\)\s*\[\s*[01]|\([^\n(\[]{0,3}\[\^[#?][^\n$]{0,60}?\/\w*\s*\)\s*\[\s*[01]|(?:\^|\.[*+]|\[\^[#?][^\n$]{0,60}?\/)[^\n]{0,60}?\)\s*\[\s*0)\s*\]/
          Utf8.tolerant(/\A\s*\.(?:split\s*\((?!\s*[\w$.]*\b(?:host|hostname|origin)\s*\))[^)]*\)\s*(?:\[\s*(?!0\s*\])|\.(?:pop|at)\b|\.slice\s*\(\s*(?!0\s*,|[3-9]\s*\)))|match\s*\((?!#{front})|replace\s*\(\s*\/\^?\.[*+](?!\??\\\/\\\/\[\^\\?\/)|(?:slice|substr|substring)\s*\(\s*(?!0\s*,|\d\s*\)|[\w.$]*\b(?:protocol|origin|host|hostname)\.length|[\w.$]*\bindexOf\s*\(\s*(["'`]) \1\s*,\s*[6-9]\s*\)))/)
        end

        URL_PART_WINDOW = 120

        # Can the source at [b, e) decide where a navigation goes? Sending the page to its own URL
        # (`location.href = location.href.split("?")[0]`) or carrying the query along whole
        # (`"/login" + location.search`) stays on a URL the app wrote. A value taken OUT of the URL
        # (`.slice(1)`, `.split("next=")[1]`) or handed to a call
        # (`new URL(location.href).searchParams.get(…)`) does not. Of a whole URL, a call gives back the
        # URL with something changed in it (`updateParam(location.href,"page",2)`), unless it is named
        # for taking a value out or one is taken from its result. `"".concat(…)` is Babel's `+`. A
        # referrer is a whole URL as well, never a `javascript:` one, and leads back where the visitor was.
        # A variable holds what was taken out already, which is only judged by where it stands.
        private def self.steers?(bytes : Bytes, twin : Twin?, calls : Array(Call), label : String, lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          return false if twin && JsScan.no_scheme.matches?(twin.text_at(e, SIGN_WINDOW))
          return twin.nil? || !host_settled?(bytes, twin, lo, b, query: label.ends_with?(QUERY)) if given?(label)
          return opens_url?(bytes, twin, label, lo, b) if read_from_name?(label)
          whole_url = WHOLE_LINK.includes?(label)
          return true unless whole_url || SIGNED.includes?(label)
          part_steers?(bytes, twin, calls, label, lo, b, e, hi, whole_url)
        end

        # What begins with a sign of its own, and leads to a place of the page as long as it does.
        SIGNED = {"location.hash", "location.search"}

        # Does a whole URL, or a query or a hash with its first sign, lose what keeps it on the page?
        private def self.part_steers?(bytes : Bytes, twin : Twin?, calls : Array(Call), label : String, lo : Int32, b : Int32, e : Int32, hi : Int32, whole_url : Bool) : Bool
          # `go("/list"+location.search)`
          kept = whole_url || put_behind?(bytes, lo, b)
          return true if calls.any? do |call|
                           reads_url?(bytes, lo, b, call) && (kept ? takes_out?(bytes, lo, b, call, hi) : !adds_to?(bytes, twin, lo, call))
                         end
          k = skip_space(bytes, e, hi)
          k = sign_kept(bytes, twin, k, hi) if twin && !whole_url
          return false unless k < hi && (bytes[k] == '.'.ord || bytes[k] == '['.ord)
          !whole_url || own_part_taken?(bytes, lo, b, e, k, hi)
        end

        # `.replace(/[^\w\/-]/g,"")` leaves no `:`, and no host either without a `/` or a `.`.
        class_getter no_scheme : Regex do
          left = %r{\\[wd\-]|[a-zA-Z]-[a-zA-Z]|0-9|[\w?=&%#+,]|-(?=\])}
          Utf8.tolerant(%r{\A\s*\.replace(?:All)?\s*\(\s*/\[\^(?:(?:#{left}|\\?/)++|(?:#{left}|\\?\.)++)\]\+?/[a-z]*g[a-z]*\s*,\s*(["'`])[\w\-]*\1\s*\)})
        end

        # Behind the calls at `k` that leave a `location.hash` its `#` and a `location.search` its `?`, or `k`:
        # `location.hash.split("?")[0]` still only leads to a place on the page, or to an element of it.
        private def self.sign_kept(bytes : Bytes, twin : Twin, k : Int32, hi : Int32) : Int32
          MAX_KEPT.times do
            k = skip_space(bytes, k, hi)
            return k unless k < hi && (found = JsScan.keeps_sign.match(twin.text_at(k, SIGN_WINDOW)))
            open = bytes.index('('.ord.to_u8, k) || return k
            close = close_of(bytes, open, hi)
            # `[0]`
            close = close_of(bytes, bytes.index('['.ord.to_u8, close) || return(k), hi) if found[1]? || found[2]?
            return k if close <= k
            k = close
          end
          k
        end

        MAX_KEPT = 6
        class_getter keeps_sign : Regex do
          text = /(?:"[^"#?]*"|'[^'#?]*'|`[^`#?]*`)/
          # Begins with what is no sign, or takes all but one.
          pattern = %r{/(?:\[\^[#?][^\]\n]*\][+*]?|(?:\\[/.()\[\]\-+*$|&=!:]|[\w\-&=:,]|\[(?!\^)[^\]#?\n]*\]|\((?!\?)[^()#?\n]*\))(?:[^/#\n\\\[|]|\\[^?#\n]|\|(?!\[?\^|\.)|\[[^\]#?\n]*\])*)/[a-z]*}
          Utf8.tolerant(%r{\A\.(?:(?:trim|toString|toLowerCase|toUpperCase|concat)\s*\(|(?:slice|substr|substring)\s*\(\s*0\s*,|split\s*\(\s*(?:"[^"#]*"|'[^'#]*'|`[^`#]*`)\s*(?:,\s*\d+\s*)?\)\s*(\[)\s*0\s*\]|match\s*\(\s*/\^?\\?[#?][^\n]{0,80}?/[a-z]*\s*\)\s*(\[)\s*0\s*\]|replace(?:All)?\s*\(\s*(?:#{text}\s*,|#{pattern}\s*,|(?:"[^"\n]*"|'[^'\n]*'|/(?:[^/\n\\]|\\.)+/[a-z]*)\s*,\s*["'`][#?]))})
        end

        # Is the source at `b` put behind a text that is not empty?
        private def self.put_behind?(bytes : Bytes, lo : Int32, b : Int32) : Bool
          plus = skip_space_back(bytes, path_start(bytes, b, lo), lo) - 1
          return false unless plus > lo && bytes[plus] == '+'.ord
          k = skip_space_back(bytes, plus, lo)
          !(k - 2 >= lo && bytes[k - 1].in?('"'.ord, '\''.ord) && bytes[k - 2] == bytes[k - 1])
        end

        # Is the source at `b` what the call is given, to do something with it?
        private def self.reads_url?(bytes : Bytes, lo : Int32, b : Int32, call : Call) : Bool
          !call.kind.condition? && call.holds?(b) && !word_before?(bytes, lo, call.open, CONCAT)
        end

        # Is the variable at `b` the front of the URL: alone, one of two, the first argument of a call, or behind
        # nothing but a scheme or a slash (`"https://"+host`, `"/"+next`)?
        private def self.opens_url?(bytes : Bytes, twin : Twin?, label : String, lo : Int32, b : Int32) : Bool
          return false unless twin && label.ends_with?(TAKEN)
          i = b
          loop do
            start = path_start(bytes, i, lo)
            i = skip_space_back(bytes, start, lo)
            next i = word_start(bytes, i, lo) if LED_BY.any? { |word| word_before?(bytes, lo, i, word) }
            return true if i <= lo
            return OPENERS.includes?(bytes[i - 1]) unless JOINERS.includes?(bytes[i - 1])
            i = before_joiner(bytes, twin, lo, i, start) || return false
          end
        end

        # Where that stands which the joiner in front of `i` lets through to the front of the URL, or nil: a bracket, the
        # backtick of a template, or a scheme with its `+`. The name begins at `start`.
        private def self.before_joiner(bytes : Bytes, twin : Twin, lo : Int32, i : Int32, start : Int32) : Int32?
          case bytes[i - 1]
          when '('.ord then i - 1
          when '['.ord then i - 1 unless picks?(bytes, lo, i - 1) # `[next,q].join("?")`, not `pages[next]`
          when '`'.ord
            i - 1 if start - i <= SCHEME_SPAN && JsScan.scheme_only.matches?(twin.text_at(i, start - i).rstrip.rchop("${"))
          else
            i = skip_space_back(bytes, i - 1, lo) if bytes[i - 1] == '+'.ord
            scheme_start(bytes, twin, lo, i)
          end
        end

        # Does the `[` at `open` pick something out of what stands in front of it?
        private def self.picks?(bytes : Bytes, lo : Int32, open : Int32) : Bool
          open > lo && (bytes[open - 1].in?(')'.ord, ']'.ord) || ident_char?(bytes[open - 1].unsafe_chr))
        end

        LED_BY      = {"new", "await", "return"}.map(&.to_slice)
        OPENERS     = "=?:|&>!{};\n".to_slice
        JOINERS     = "([`+\"'".to_slice
        class_getter scheme_only : Regex { Utf8.tolerant(%r{\A(?:(?:https?:)?//?)?\z}i) }
        SCHEME_SPAN = 20

        # Where the string that ends at `stop` starts, when all it holds is a scheme.
        private def self.scheme_start(bytes : Bytes, twin : Twin, lo : Int32, stop : Int32) : Int32?
          return unless stop - 2 >= lo && bytes[stop - 1].in?('"'.ord, '\''.ord, '`'.ord)
          open = {stop - SCHEME_SPAN, lo}.max
          start = bytes[open...stop - 1].rindex(bytes[stop - 1]) || return
          start += open
          start if JsScan.scheme_only.matches?(twin.text_at(start + 1, stop - start - 2))
        end

        private def self.own_part_taken?(bytes : Bytes, lo : Int32, b : Int32, e : Int32, k : Int32, hi : Int32) : Bool
          part_taken?(bytes, k, hi) || path_cut?(bytes, lo, b, e, k, hi)
        end

        # `location.pathname.slice(3)` with nothing in front of it that names the host, as it is, decoded or
        # as one of two values: what is left of `/en//evil.test` is another host. A whole URL cut there has
        # only lost its scheme.
        class_getter short_cut : Regex { Utf8.tolerant(/\A\s*\.(?:slice|substr|substring)\s*\(\s*[1-9]\s*\)/) }
        PATHNAME = "pathname".to_slice

        private def self.path_cut?(bytes : Bytes, lo : Int32, b : Int32, e : Int32, k : Int32, hi : Int32) : Bool
          return false unless word_before?(bytes, b, e, PATHNAME)
          leads?(bytes, lo, skip_space_back(bytes, path_start(bytes, b, lo), lo)) && JsScan.short_cut.matches?(Utf8.text(bytes[k, {hi - k, URL_PART_WINDOW}.min]))
        end

        # Is what starts at `i` the front of the value that starts at `lo`?
        private def self.leads?(bytes : Bytes, lo : Int32, i : Int32) : Bool
          return true if i == lo
          case bytes[i - 1]
          when '('.ord                            then !word_before?(bytes, lo, i - 1, CONCAT)
          when '|'.ord, '&'.ord, '?'.ord, ':'.ord then true
          when '='.ord                            then i - 2 < lo || !(bytes[i - 2].unsafe_chr.in?('=', '!'))
          else                                         false
          end
        end

        # What is read off a parsed URL: `new URL(location.href).searchParams.get("next")`,
        # `url.parse(location.href,true).query.next`, `/next=(.*)/.exec(location.href)[1]`.
        class_getter url_member : Regex { Utf8.tolerant(/\A\s*(?:\??\.\s*(?:(?:searchParams|query|search|hash|params?)\b(?!\s*=(?!=))|(?:get\w*|attr)\s*\()|\[)/) }
        # The same off a parser that gives the parameters themselves: `qs.parse(location.href).next`.
        class_getter parsed_member : Regex { Utf8.tolerant(/\A\s*\??\.\s*(?!(?:href|origin|host\w*|port|protocol|path\w*|toString|source|length)\b)[\w$]+(?!\s*=(?!=))/) }
        # A function named for the value it finds in a URL, not for what it does to the URL.
        class_getter value_getter : Regex { /param|quer|extract|\bexec\b|\bmatch\b|(?:url|query)vars?|\Aget\z|\Agup\z|\Aqs\z|\Aget\w*(?:redirect|return|next|dest|target|goto|callback|key|value|qs|arg)/i }
        # `URL_add_parameter`, `getUrlWithParam`.
        class_getter url_editor : Regex { /(?-i:(?:[Uu]rl|URL|[Uu]ri|URI|[Hh]ref|[Ll]ink)_?(?:[Ww]ith(?:out)?|[Aa]dd|[Ss]et|[Uu]pdate|[Rr]eplace|[Rr]emove|[Aa]ppend)(?![a-z]))|\A_*(?:set|update|upsert|replace|add|remove|delete|clear|change|strip|clean|toggle|append|insert|build|make|create|with|merge|edit|modify|stringify|serialize)/i }

        private def self.takes_out?(bytes : Bytes, lo : Int32, b : Int32, call : Call, hi : Int32) : Bool
          stop = skip_space_back(bytes, call.open, lo)
          start = word_start(bytes, stop, lo)
          name = String.new(bytes[start, stop - start])
          return true if JsScan.value_getter.matches?(name) && !edits_url?(bytes, lo, start, name, call)
          after = skip_space(bytes, call.close + 1, hi)
          while after < hi && bytes[after] == ')'.ord && groups_only?(bytes, lo, b, after) # `(new URL(…)).searchParams`
            after = skip_space(bytes, after + 1, hi)
          end
          return false unless after < hi
          rest = Utf8.text(bytes[after, {hi - after, URL_PART_WINDOW}.min])
          JsScan.url_part.matches?(rest) || JsScan.url_member.matches?(rest) ||
            (name.matches?(/parse/i) && JsScan.parsed_member.matches?(rest))
        end

        # Does the function called at `start` give the URL back, changed? jQuery BBQ's
        # `$.param.querystring(url,"lang=en")` does. With the URL alone it reads the query.
        private def self.edits_url?(bytes : Bytes, lo : Int32, start : Int32, name : String, call : Call) : Bool
          return true if JsScan.url_editor.matches?(name)
          name == "querystring" && call.commas > 0 && word_before?(bytes, lo, {start - 1, lo}.max, PARAM)
        end

        # Does the call give the query back with something more: `withParam(location.search,"a","b")`? A minifier leaves no
        # name, but the one that takes a value out is told which (`(0,c.f)(location.search,"next")`, not `!1`). Not when
        # something is read off what it gives (`parse(location.search,!0).next`), nor one named for taking the sign off.
        private def self.adds_to?(bytes : Bytes, twin : Twin?, lo : Int32, call : Call) : Bool
          return false unless call.comma
          stop = skip_space_back(bytes, call.open, lo)
          stop -= 1 if stop > lo && bytes[stop - 1] == ')'.ord # `(0,c.f)(`
          start = word_start(bytes, stop, lo)
          name = String.new(bytes[start, stop - start])
          adds = if name.size > 2 || twin.nil?
                   edits_url?(bytes, lo, start, name, call) && !JsScan.takes_off.matches?(name)
                 else
                   JsScan.second_flag.matches?(twin.text_at(call.open, URL_PART_WINDOW))
                 end
          adds && !read_off?(bytes, call)
        end

        # Is a member of what the call gives read, as far as its end can be seen?
        private def self.read_off?(bytes : Bytes, call : Call) : Bool
          limit = {call.open + WINDOW, bytes.size}.min
          i = closed_at(bytes, call.open, limit) || return true
          while bytes[i = skip_space(bytes, i, limit)]? === ')'
            i += 1
          end
          bytes[i]?.in?('.'.ord, '['.ord) || (bytes[i]? === '?' && bytes[i + 1]? === '.')
        end

        class_getter second_flag : Regex { Utf8.tolerant(/\A\([^(),"'`]{1,60},\s*(?:![01]|true|false|\d)/) }
        # `removeHash`, and `createRedirectUrl`, which finds where to go in the query.
        class_getter takes_off : Regex { /strip|clean|remove|delete|clear|redirect|next|return|dest|target|goto|callback/i }

        PARAM = "param".to_slice

        # Does what follows a whole URL at `e` take a part out of it? A short copy, not a match at an
        # offset: PCRE re-validates the whole script per call.
        private def self.part_taken?(bytes : Bytes, e : Int32, hi : Int32) : Bool
          JsScan.url_part.matches?(Utf8.text(bytes[e, {hi - e, URL_PART_WINDOW}.min]))
        end

        # The calls that matter by name. The HTML escapers are the names libraries and apps share
        # (`DOMPurify.sanitize`, `_.escape`, `escapeHtml`), and jQuery's `.text(…)`.
        private enum CallKind
          Plain
          Condition # `if (…)`: tested, not used
          Request   # `fetch(…)`, `$.get(…)`: a URL, for what that brings back
          Url       # `new URL(…, base)`
          Encoder
          Decoder
          Markup
          Number
          Search # `.replace(what, …)`, `.split(what)`: the first argument is looked for, not kept
          Lookup # `document.getElementById(…)`: picks an element of the page
        end

        CALL_KINDS = {
          "if" => CallKind::Condition, "while" => CallKind::Condition, "for" => CallKind::Condition,
          "switch" => CallKind::Condition, "URL" => CallKind::Url, "encodeURIComponent" => CallKind::Encoder,
          "decodeURIComponent" => CallKind::Decoder, "decodeURI" => CallKind::Decoder, "unescape" => CallKind::Decoder,
          "sanitize" => CallKind::Markup, "sanitizeHtml" => CallKind::Markup, "sanitizeHTML" => CallKind::Markup,
          "escape" => CallKind::Markup, "escapeHtml" => CallKind::Markup, "escapeHTML" => CallKind::Markup,
          "esc" => CallKind::Markup, "escape_html" => CallKind::Markup, "htmlEscape" => CallKind::Markup,
          "htmlEncode" => CallKind::Markup, "encodeHTML" => CallKind::Markup, "encodeHtml" => CallKind::Markup,
          "filterXSS" => CallKind::Markup, "xss" => CallKind::Markup, "escapeExpression" => CallKind::Markup,
          "htmlspecialchars" => CallKind::Markup, "htmlEntities" => CallKind::Markup, "createTextNode" => CallKind::Markup,
          "text" => CallKind::Markup, "parseInt" => CallKind::Number, "parseFloat" => CallKind::Number,
          "Number" => CallKind::Number, "test" => CallKind::Number, "Date" => CallKind::Number,
          "getElementById" => CallKind::Lookup, "querySelector" => CallKind::Lookup, "querySelectorAll" => CallKind::Lookup,
          "getElementsByClassName" => CallKind::Lookup, "getElementsByName" => CallKind::Lookup,
          "fetch" => CallKind::Request, "get" => CallKind::Request, "post" => CallKind::Request,
          "getJSON" => CallKind::Request, "ajax" => CallKind::Request,
        }.map { |name, kind| {name.to_slice, kind} }

        # A call's parentheses, as the byte offsets of `(`, of `)` and of the first `,` between its
        # arguments, and how many of those there are.
        private record Call, open : Int32, close : Int32, comma : Int32?, commas : Int32, kind : CallKind do
          def holds?(pos : Int32) : Bool
            open < pos < close
          end
        end

        # The calls in [lo, hi), inner before outer, one never closed there running to `hi`. A
        # plain group is no call. One pass for the whole side: walking back from each source
        # instead made a script that is one long comma-joined statement 16x slower.
        #
        # Stripped code keeps its regex literals, so `/\)/` and `/[^)]/` hold brackets that belong to
        # no call: one behind a backslash is skipped, and a `)` closes nothing that a `[` opened.
        private def self.calls_in(bytes : Bytes, lo : Int32, hi : Int32) : Array(Call)
          calls = [] of Call
          opened = [] of {Int32, Int32?, Int32}
          i = lo
          while i < hi
            case bytes[i]
            when '\\'.ord         then i += 1
            when '('.ord, '['.ord then opened << {i, nil, 0}
            when ')'.ord
              close_call(calls, bytes, lo, opened.pop, i) if opened.last?.try { |entry| bytes[entry[0]] == '('.ord }
            when ']'.ord
              opened.rindex { |entry| bytes[entry[0]] == '['.ord }.try { |at| opened.truncate(0, at) }
            when ','.ord
              if last = opened.last?
                opened[-1] = {last[0], last[1] || i, last[2] + 1}
              end
            end
            i += 1
          end
          opened.reverse_each { |entry| close_call(calls, bytes, lo, entry, hi) }
          calls
        end

        private def self.close_call(calls : Array(Call), bytes : Bytes, lo : Int32, entry : {Int32, Int32?, Int32}, at : Int32) : Nil
          open, comma, commas = entry
          return unless bytes[open] == '('.ord
          kind = call_kind(bytes, lo, open) || return
          calls << Call.new(open, at, comma, commas, kind)
        end

        # What the `(` at `pos` calls, or nil when it only groups.
        private def self.call_kind(bytes : Bytes, lo : Int32, pos : Int32) : CallKind?
          stop = skip_space_back(bytes, pos, lo)
          return nil unless stop > lo
          if bytes[stop - 1].in?(')'.ord, ']'.ord) # `f()(…)`, `t[0](…)`
            stop = indirect_name(bytes, lo, stop) || return CallKind::Plain
          end
          word = bytes[(start = word_start(bytes, stop, lo)), stop - start]
          return nil if word.empty? || word == RETURN
          CALL_KINDS.each { |(name, kind)| return kind if name == word }
          method_kind(bytes, lo, start, word)
        end

        # Where the name ends in the `(0,r.sanitize)` that ends at `stop`, as a bundler calls what a module imports.
        private def self.indirect_name(bytes : Bytes, lo : Int32, stop : Int32) : Int32?
          return unless bytes[stop - 1] == ')'.ord
          name = skip_space_back(bytes, stop - 1, lo)
          i = path_start(bytes, name, lo)
          front = skip_space_back(bytes, i, lo)
          name if i < name && front - 3 >= lo && bytes[front - 3, 3] == INDIRECT
        end

        INDIRECT = "(0,".to_slice

        # The same for the names that say enough only behind the right object, or behind any.
        private def self.method_kind(bytes : Bytes, lo : Int32, start : Int32, word : Bytes) : CallKind
          return CallKind::Number if word_before?(bytes, lo, start - 1, MATH)
          return CallKind::Markup if word == ENCODE && word_before?(bytes, lo, start - 1, HE)
          return CallKind::Search if SEARCHES.includes?(word) && start > lo && bytes[start - 1] == '.'.ord &&
                                     LIBRARIES.none? { |name| word_before?(bytes, lo, start - 1, name) }
          CallKind::Plain
        end

        RETURN = "return".to_slice
        MATH   = "Math".to_slice
        HE     = "he".to_slice # the `he` library's `he.encode(…)`
        ENCODE = "encode".to_slice
        # `_.split(text, "=")`, and the same of a module's default export.
        LIBRARIES = {"_", "default"}.map(&.to_slice)
        SEARCHES  = {"replace", "replaceAll", "split"}.map(&.to_slice)

        # Methods that say something about a string and give none of it back.
        MEASURES = {"indexOf", "lastIndexOf", "includes", "startsWith", "endsWith", "search", "charCodeAt", "charAt", "localeCompare"}.map(&.to_slice)
        LENGTH   = "length".to_slice

        # Is the source at [b, e) only written, compared, measured or tested? Follows the value out
        # of the members and calls around it: `new URLSearchParams(location.search).get("a")==="1"`.
        private def self.judged?(bytes : Bytes, calls : Array(Call), lo : Int32, b : Int32, e : Int32, hi : Int32) : Bool
          return true if compared_before?(bytes, lo, b)
          k = e
          loop do
            k, measured = member_end(bytes, k, hi)
            return true if measured || tested_at?(bytes, k, hi) || counted?(bytes, k, hi)
            k = default_end(bytes, k, hi)
            return false unless k < hi && bytes[k] == ')'.ord
            return false unless groups_only?(bytes, lo, b, k) || calls.any? { |call| call.close == k && !call.kind.condition? }
            k += 1
          end
        end

        # `page-1`, `page/10`: a number comes of it.
        private def self.counted?(bytes : Bytes, k : Int32, hi : Int32) : Bool
          k < hi && bytes[k].in?('-'.ord, '*'.ord, '/'.ord, '%'.ord)
        end

        # Past a literal a missing value falls back to (`(location.hash||"#home")==="#home"`), or `k`.
        private def self.default_end(bytes : Bytes, k : Int32, hi : Int32) : Int32
          return k unless k + 1 < hi && bytes[k].in?('|'.ord, '?'.ord) && bytes[k + 1] == bytes[k]
          i = skip_space(bytes, k + 2, hi)
          return k unless i < hi && bytes[i].in?('"'.ord, '\''.ord)
          quote = bytes[i]
          i = skip_space(bytes, i + 1, hi) # a string is blank here
          i < hi && bytes[i] == quote ? skip_space(bytes, i + 1, hi) : k
        end

        # Is the `)` at `k` that of a plain group around the source at `b`, not of a call?
        private def self.groups_only?(bytes : Bytes, lo : Int32, b : Int32, k : Int32) : Bool
          each_around(bytes, lo, b) do |i|
            return false if bytes[i] == '='.ord && operator_start(bytes, lo, i) # it is kept under a name
            return call_kind(bytes, lo, i).nil? if bytes[i] == '('.ord && close_of(bytes, i, k + 1) == k + 1
          end
          false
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
          closed_at(bytes, i, hi) || hi
        end

        # The same, or nil when it is not closed before `hi`. What stands in square brackets is
        # skipped whole, for the `)` in `/[^)]/`.
        private def self.closed_at(bytes : Bytes, i : Int32, hi : Int32) : Int32?
          open = bytes[i]
          close = open == '('.ord ? ')'.ord : ']'.ord
          depth = 0
          while i < hi
            case bytes[i]
            when '\\'.ord then i += 1
            when open     then depth += 1
            when close    then return i + 1 if (depth -= 1) == 0
            when '['.ord
              i = close_of(bytes, i, hi)
              next
            end
            i += 1
          end
          nil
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

        # How a source in front of the sink comes to it. Joined to it (`$(location.hash).html(x)`,
        # `fetch(location.hash.slice(1)).then(t=>el.innerHTML=t)`) it is there. In a condition, or
        # behind a `,` or a `?`, it is another expression, whose value goes on only through a name:
        # `e=location.hash.slice(1),el.innerHTML=e`. The value that the sink takes is at [to, hi), none for one that
        # has no name of the statement in it.
        private def self.hands_on(bytes : Bytes, twin : Twin?, calls : Array(Call), use : Use, label : String, lo : Int32,
                                  b : Int32, e : Int32, from : Int32, to : Int32, hi : Int32) : Reach
          around = calls.select(&.holds?(b))
          unless around.any?(&.kind.condition?)
            return Reach::No if around.any? { |call| call.close < from && gives_elements?(bytes, lo, call) }
            if request = around.find(&.kind.request?)
              return Reach::No if refreshes?(bytes, twin, calls, request, label, b, e, true)
              return Reach::Yes if request.close >= from # `$.get(url,t=>el.innerHTML=t)`
            end
            # `t="#"+hash;$(t).html("x")`: jQuery looks for it.
            return Reach::Yes if joined?(bytes, e, from) && !label.ends_with?(MIXED)
          end
          to < hi ? arrives(bytes, twin, use, label, lo, b, e, from, to, hi) : Reach::No
        end

        # Does the value at [to, hi) have a word in it that stands in [lo, from) too? Nothing that was kept there
        # comes into it otherwise.
        private def self.shares_word?(bytes : Bytes, lo : Int32, from : Int32, to : Int32, hi : Int32) : Bool
          i = to
          while i < hi
            stop = word_end(bytes, i, hi)
            return true if stop > i && !bytes[i].unsafe_chr.ascii_number? && word_in?(bytes, bytes[i, stop - i], lo, from)
            i = stop + 1
          end
          false
        end

        # jQuery's methods that give back elements, whatever they are given:
        # `$("#share").attr("href",location.href).html("Share")`.
        RECEIVERS = {"attr", "prop", "val", "css", "data", "find", "filter", "closest", "children", "parents", "siblings",
                     "not", "addClass", "removeClass", "toggleClass"}.map(&.to_slice)

        private def self.gives_elements?(bytes : Bytes, lo : Int32, call : Call) : Bool
          call.kind.plain? && RECEIVERS.includes?(call_name(bytes, lo, call.open))
        end

        # `this.next` and `window.next` are variables too.
        GLOBALS = {"window", "self", "globalThis", "this", "top", "document"}.map(&.to_slice)

        # Does the expression with a source that ends at `e` go on into the sink at `from`: as the
        # sink's own receiver, or around it, as the callback of a chain? A link further along the
        # chain has nothing of it (`$(a).attr("href", location.href).find(b).html(x)`).
        private def self.joined?(bytes : Bytes, e : Int32, from : Int32) : Bool
          apart = false
          left = nil # just past the last bracket that held the source
          i = e
          while i < from
            case bytes[i]
            when '\\'.ord then i += 1
            when '('.ord, '['.ord
              stop = closed_at(bytes, i, from) || return !apart
              left = stop if bytes[i] == '['.ord && left && skip_space(bytes, left, from) == i
              i = stop
              next
            when ')'.ord, ']'.ord
              apart = false
              left = i + 1
            else apart ||= separates?(bytes, i)
            end
            i += 1
          end
          !apart && (left.nil? || skip_space(bytes, left, from) == from)
        end

        # `,`, `&&`, `||` and the `?` of a ternary: what follows is another expression.
        private def self.separates?(bytes : Bytes, i : Int32) : Bool
          case bytes[i]
          when ','.ord          then true
          when '&'.ord, '|'.ord then bytes[i + 1] == bytes[i]
          when '?'.ord          then bytes[i + 1] != '.'.ord
          else                       false
          end
        end

        # Names that one source is followed through, which bounds what a run of `a=a=a=…` costs.
        MAX_NAMES = 8

        # What the label of a source ends with that a name holds which the statement gave it to. Nobody has looked at
        # what becomes of it there, so only what is plain to see holds it back. QUERY is the page's own, whole.
        GIVEN = " given"
        QUERY = " given query"

        # How the source at [b, e) comes into the value that the sink takes at [to, hi): through the names it is given to, and
        # those that are given one of them on the way (`m=e.data,u=m.url,location.href=u`). Each is judged where it
        # stands, as the source itself would be: `n=location.search.slice(1),location.replace(base+n)` leads nowhere else.
        private def self.arrives(bytes : Bytes, twin : Twin?, use : Use, label : String, lo : Int32, b : Int32, e : Int32,
                                 from : Int32, to : Int32, hi : Int32) : Reach
          return Reach::No if twin && (twin.walks += 1) > MAX_WALKS
          names = first_given(bytes, use.navigation? ? twin : nil, lo, b)
          return Reach::No if names.empty?
          label = given_label(bytes, twin, lo, label, b, e)
          ahead = Ahead.new(from)
          depth = low = 0 # of brackets, from where the source stands
          i = e
          while i < from && names.size.in?(1...MAX_NAMES)
            case bytes[i]
            when '\\'.ord then i += 1
            when '='.ord  then assign_on(bytes, twin, use, label, lo, i, from, names, ahead, depth == low)
            when '('.ord
              depth += 1
              hold_on(bytes, twin, use, label, lo, i, from, names, ahead)
            when ')'.ord then low = {low, depth -= 1}.min
            end
            i += 1
          end
          given_reach(bytes, twin, use, label, names, to, hi, carried: false)
        end

        # The label of a name that the source at [b, e) is given to.
        private def self.given_label(bytes : Bytes, twin : Twin?, lo : Int32, label : String, b : Int32, e : Int32) : String
          return HASH_GIVEN if label == SIGNED[0]
          "#{source_name(label)}#{own_query?(bytes, twin, lo, label, b, e) ? QUERY : GIVEN}"
        end

        HASH_GIVEN = "location.hash#{GIVEN}"
        # How many sources of one script are followed so. Real ones need under twenty.
        MAX_WALKS = 1024

        # Where the next of the names is read, so that what reads none of them is not walked through: `a=b=c=…`.
        private class Ahead
          def initialize(@stop : Int32)
            @at = @count = -1
          end

          # Is one of the `names` read in [i, stop)?
          def read?(bytes : Bytes, lo : Int32, i : Int32, stop : Int32, names : Array(Bytes)) : Bool
            if @at < i || @count != names.size
              @at = JsScan.next_read(bytes, lo, i, @stop, names)
              @count = names.size
            end
            @at < stop
          end

          def forget : Nil
            @at = -1
          end
        end

        # Where the first word in [i, hi) starts that reads one of the `names`, or `hi`.
        protected def self.next_read(bytes : Bytes, lo : Int32, i : Int32, hi : Int32, names : Array(Bytes)) : Int32
          while i < hi
            stop = word_end(bytes, i, hi)
            return i if stop > i && names.any? { |name| reads?(bytes, lo, i, stop, name) }
            i = stop + 1
          end
          hi
        end

        # Is the source at [b, e) the page's whole query, but for its `?`, and nothing that was taken out of it? Of a name
        # that keeps some of it, what it goes on with says so: `q+"&x="+…`.
        private def self.own_query?(bytes : Bytes, twin : Twin?, lo : Int32, label : String, b : Int32, e : Int32) : Bool
          return false if twin.nil? || source_name(label) != SIGNED[1]
          return JsScan.goes_on.matches?(twin.text_at(e, SIGN_WINDOW)) if label.ends_with?(TAKEN)
          before = skip_space_back(bytes, path_start(bytes, b, lo), lo)
          !(before > lo && bytes[before - 1].in?('('.ord, ','.ord) && call_around(bytes, lo, b).try { |open| call_kind(bytes, lo, open) }) &&
            !JsScan.picked.matches?(twin.text_at(e, SIGN_WINDOW))
        end

        class_getter goes_on : Regex { Utf8.tolerant(/\A\s*+\+\s*+["'`][?&]/) }
        class_getter picked : Regex do
          part = /\[|\.\s*+(?:match|split\s*+\(\s*+["'`](?!&?["'`])[^"'`?#]+["'`]|split\s*+\(\s*+["'`]&["'`]\s*+\)\s*+\[)/
          # `.slice(1)` takes the `?` off, `.slice(5)` the name of a parameter as well.
          cut = /\.\s*+(?:(?:slice|substr(?:ing)?)\s*+\(\s*+(?![01]?\s*+\))|replace\s*+\(\s*+(?!["'`]\?["'`]|\/\^?(?:\\\?|\[\\?\?#?\])\/))/
          Utf8.tolerant(/\A\s*+(?:\.\s*+(?:slice|substr(?:ing)?)\s*+\(\s*+1\s*+\)\s*+)?(?:#{part}|#{cut})/)
        end

        # What the `=` at `i` does to the `names`: it gives one of them to another, or the name of a callback, or takes
        # a name away that gets something else, when it is `sure` to run: no bracket opens there that the source stands
        # outside of, the other half of a choice (`a?(e=location.hash,f()):(f(),e="")`).
        private def self.assign_on(bytes : Bytes, twin : Twin?, use : Use, label : String, lo : Int32, i : Int32, from : Int32,
                                   names : Array(Bytes), ahead : Ahead, sure : Bool) : Nil
          unless at = operator_start(bytes, lo, i)
            add_parameters(bytes, twin, use, label, lo, i, names) if bytes[i + 1] == '>'.ord
            return
          end
          stop = ahead.read?(bytes, lo, i + 1, from, names) ? value_end(bytes, i + 1, from, false) : i + 1
          if ahead.read?(bytes, lo, i + 1, stop, names) && !given_reach(bytes, twin, use, label, names, i + 1, stop, carried: true).no?
            add_targets(bytes, lo, at, names)
          elsif sure && at == i
            ahead.forget if drop_target(bytes, lo, at, names)
          end
        end

        # The same for the call whose `(` is at `open`, which may keep one of them: `o.push(a)`, `o.set("a",a)`. An address
        # has to ask for it again (`o.get("a")`), as what is set in a query is encoded (`u.searchParams.set("a",a),location.href=u`).
        private def self.hold_on(bytes : Bytes, twin : Twin?, use : Use, label : String, lo : Int32, open : Int32, from : Int32, names : Array(Bytes),
                                 ahead : Ahead) : Nil
          return unless ahead.read?(bytes, lo, open + 1, from, names)
          name = call_name(bytes, lo, open)
          return unless name.in?(HOLDERS) || name.in?(KEEPERS)
          stop = closed_at(bytes, open, from) || return
          return if given_reach(bytes, twin, use, label, names, open + 1, stop, carried: true).no?
          count = names.size
          add_holder(bytes, lo, open, open, names)
          names << "#{Utf8.text(names.pop)}.get".to_slice if use.navigation? && name.in?(SET) && names.size > count
        end

        # The names that the statement gives the source at `b` to: each that an `=` in front of it assigns, the variable of
        # a `for(n of …)`, and the array of an `o.push(…)`. All of them, since the first `=` may be one in a regex literal
        # (`e=/[?&]q=([^&]*)/.exec(location.search)`). Of an `address`, none that begins with a path or a host of
        # the app's own: `n="/list?tab="+tab(location.search),location.href=n`.
        private def self.first_given(bytes : Bytes, address : Twin?, lo : Int32, b : Int32) : Array(Bytes)
          names = [] of Bytes
          each_around(bytes, lo, b) do |i|
            if bytes[i] == '('.ord
              add_holder(bytes, lo, i, b, names)
            elsif bytes[i] == '='.ord && (at = operator_start(bytes, lo, i))
              add_targets(bytes, lo, at, names) unless address && starts_own?(bytes, address, lo, i + 1, b)
            end
            break if names.size >= MAX_NAMES
          end
          names
        end

        # Does the value at `i`, which has the source at `b` in it, begin with a path or a host of the app's own? Not when
        # the source is the first of it, or a name that is not the page's `location`.
        private def self.starts_own?(bytes : Bytes, twin : Twin, lo : Int32, i : Int32, b : Int32) : Bool
          first = skip_space(bytes, i, b)
          return false if first >= path_start(bytes, b, lo)
          stop = argument_path_end(bytes, first)
          return false if stop > first && !AsciiBytes.index(bytes[first, stop - first], LOCATION)
          JsScan.own_host.matches?(twin.text_at(i, OWN_HOST_WINDOW))
        end

        # Adds the parameters of the function with the `=>` at `arrow`, when one of the `names` is what the call that takes
        # it works on: `a.split("&").map(x=>…)`, `$.each(a,(i,x)=>…)`.
        private def self.add_parameters(bytes : Bytes, twin : Twin?, use : Use, label : String, lo : Int32, arrow : Int32, names : Array(Bytes)) : Nil
          i = skip_space_back(bytes, arrow, lo)
          i = i > lo && bytes[i - 1] == ')'.ord ? open_of(bytes, i - 1, lo) || return : word_start(bytes, i, lo)
          open = call_around(bytes, lo, i) || return
          return if given_reach(bytes, twin, use, label, names, chain_start(bytes, lo, open), open, carried: true).no? &&
                    given_reach(bytes, twin, use, label, names, open + 1, i, carried: true).no?
          add_words(bytes, i, arrow, names)
        end

        # The `(` that is open around what stands at `i`.
        private def self.call_around(bytes : Bytes, lo : Int32, i : Int32) : Int32?
          depth = 0
          while (i -= 1) >= lo
            depth += 1 if bytes[i] == ')'.ord
            return i if bytes[i] == '('.ord && (depth -= 1) < 0
          end
        end

        # Where the chain starts that is called at `open`: `e.split("&").map(`, `[e].map(`.
        private def self.chain_start(bytes : Bytes, lo : Int32, open : Int32) : Int32
          loop do
            open = path_start(bytes, open, lo)
            return open unless open > lo
            case bytes[open - 1]
            when ')'.ord then open = open_of(bytes, open - 1, lo) || return open
            when ']'.ord then open = bytes[lo...open].rindex('['.ord.to_u8).try(&.+(lo)) || return open
            else              return open
            end
          end
        end

        # How the best of the `names` in the value at [lo, hi) arrives there.
        private def self.given_reach(bytes : Bytes, twin : Twin?, use : Use, label : String, names : Array(Bytes), lo : Int32, hi : Int32, *,
                                     carried : Bool) : Reach
          best = Reach::No
          calls = nil
          i = lo
          while i < hi && !best.yes?
            stop = word_end(bytes, i, hi)
            if stop > i && names.any? { |name| reads?(bytes, lo, i, stop, name) }
              return Reach::Yes if i == lo && stop == hi # `b=a`
              calls ||= calls_in(bytes, lo, hi)
              # Without its strings nothing tells where an address begins.
              reach = use.navigation? && twin.nil? ? Reach::Yes : reach(bytes, twin, calls, use, label, lo, i, stop, hi, carried: carried)
              best = reach if reach > best
            end
            i = stop + 1
          end
          best
        end

        # Does the word at [i, stop) end a path that is `name`: `e.url`, and not `cfg.url`? Nothing tells it of what
        # `e?.url` belongs to.
        private def self.reads?(bytes : Bytes, lo : Int32, i : Int32, stop : Int32, name : Bytes) : Bool
          word = bytes[i, stop - i]
          return false unless name.size >= word.size && name[name.size - word.size, word.size] == word
          return false if name.size > word.size && name[name.size - word.size - 1] != '.'.ord
          start = path_start(bytes, i, lo)
          return true if start > lo && bytes[start] == '.'.ord && bytes[start - 1] == '?'.ord
          own_path_of(bytes[start, stop - start]) == name
        end

        # `path` without what it is a member of when that is the page itself, or spread: `window.next`, `...next`.
        private def self.own_path_of(path : Bytes) : Bytes
          path += 3 if path.size > 3 && path[0] == '.'.ord && path[1] == '.'.ord
          while (dot = path.index('.'.ord.to_u8)) && path[0, dot].in?(GLOBALS)
            path += dot + 1
          end
          path
        end

        # Adds the path that ends at `stop` to the names.
        private def self.add_name(bytes : Bytes, lo : Int32, stop : Int32, names : Array(Bytes)) : Nil
          start = path_start(bytes, stop, lo)
          name = own_path_of(bytes[start, stop - start])
          names << name unless name.empty? || names.includes?(name)
        end

        # Walks back from the source at `b` and yields each `(` and `[` that is open around it and each
        # `=` in front of it, but not one left of a `,`, which is another expression, nor one whose value
        # ends at a `:` before it, in the other half of a choice (`a?b=1:location.hash`).
        private def self.each_around(bytes : Bytes, lo : Int32, b : Int32, & : Int32 ->) : Nil
          closers = [] of UInt8 # of the brackets closed on the way, not yet opened
          other = false         # left of a `,`, until the bracket around both
          split = false         # the same of a `:`
          i = b
          while (i -= 1) >= lo
            c = bytes[i]
            if i > lo && bytes[i - 1] == '\\'.ord
              i -= 1 # escaped, in a regex literal
            elsif c.in?(')'.ord, ']'.ord)
              closers << c
            elsif c.in?('('.ord, '['.ord)
              next unless opens(closers, c)
              yield i
              other = split = false
            elsif closers.empty?
              other ||= c == ','.ord
              split ||= c == ':'.ord
              yield i if c == '='.ord && !other && (!split || value_end(bytes, i + 1, b, false) >= b)
            end
          end
        end

        # Takes the closer that the bracket `c` opens off `closers`. True when there is none: `c` is
        # open around the source. A `(` under a `]` is text in a regex class.
        private def self.opens(closers : Array(UInt8), c : UInt8) : Bool
          return true if closers.empty?
          if c == '['.ord
            closers.rindex(']'.ord.to_u8).try { |at| closers.truncate(0, at) }
          elsif closers.last == ')'.ord
            closers.pop
          end
          false
        end

        # Where the assignment operator that ends with the `=` at `i` starts (`||=`, `+=`), or nil for
        # `==`, `<=` and `=>`.
        private def self.operator_start(bytes : Bytes, lo : Int32, i : Int32) : Int32?
          return nil if bytes[i + 1].in?('='.ord, '>'.ord)
          return nil if i > lo && bytes[i - 1].in?('='.ord, '!'.ord, '<'.ord, '>'.ord)
          while i > lo && COMPOUND.includes?(bytes[i - 1])
            i -= 1
          end
          i
        end

        COMPOUND = "+-*/%&|^?".to_slice

        # Adds what the `=` at `at` assigns: `x=`, `o.x=`, `o["x"]=`, `[,x]=`.
        private def self.add_targets(bytes : Bytes, lo : Int32, at : Int32, names : Array(Bytes)) : Nil
          stop = skip_space_back(bytes, at, lo)
          if stop > lo && bytes[stop - 1] == ']'.ord
            open = stop - 1
            while open > lo && bytes[open] != '['.ord
              open -= 1
            end
            return add_words(bytes, open, stop, names) if word_start(bytes, open, lo) == open
            stop = open
          end
          add_name(bytes, lo, stop, names)
        end

        # Takes off the name that the `=` at `at` gives something else: `a=location.hash,…,a=document.body,a.innerHTML=x`.
        # Not one behind an `&&` or a `?`, which may not run.
        private def self.drop_target(bytes : Bytes, lo : Int32, at : Int32, names : Array(Bytes)) : Bytes?
          stop = skip_space_back(bytes, at, lo)
          start = path_start(bytes, stop, lo)
          before = skip_space_back(bytes, start, lo)
          names.delete(own_path_of(bytes[start, stop - start])) if before > lo && bytes[before - 1] == ','.ord
        end

        # Adds what the call whose `(` is at `open`, around what stands at `b`, keeps it in.
        private def self.add_holder(bytes : Bytes, lo : Int32, open : Int32, b : Int32, names : Array(Bytes)) : Nil
          stop = skip_space_back(bytes, open, lo)
          start = word_start(bytes, stop, lo)
          name = bytes[start, stop - start]
          if name == FOR
            add_words(bytes, open, b, names)
          elsif name.in?(MERGERS) && open == b # `Object.assign(o,a)`
            first = skip_space(bytes, open + 1, bytes.size)
            add_name(bytes, first, argument_path_end(bytes, first), names)
          elsif name.in?(HOLDERS) || (name.in?(KEEPERS) && open == b)
            add_name(bytes, lo, skip_space_back(bytes, start - 1, lo), names) if start > lo
          end
        end

        private def self.argument_path_end(bytes : Bytes, i : Int32) : Int32
          while i < bytes.size && (bytes[i] == '.'.ord || ident_char?(bytes[i].unsafe_chr))
            i += 1
          end
          i
        end

        FOR     = "for".to_slice
        HOLDERS = {FOR, "push".to_slice, "unshift".to_slice}
        MERGERS = {"assign", "extend"}.map(&.to_slice)
        SET     = {"set", "add"}.map(&.to_slice)
        KEEPERS = MERGERS + SET + {"splice".to_slice}

        # Adds each word of [from, to).
        private def self.add_words(bytes : Bytes, from : Int32, to : Int32, names : Array(Bytes)) : Nil
          i = from
          while i < to && names.size < MAX_NAMES
            stop = word_end(bytes, i, to)
            names << bytes[i, stop - i] if stop > i && !names.includes?(bytes[i, stop - i])
            i = stop + 1
          end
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

        # Where the value a sink takes at `to` ends: the `)` of its call, the `,` after it, or the `:` of a
        # choice that the sink stands in (`a?el.innerHTML=x:b===location.hash&&go()`). None of them in a
        # regex literal (`/^#next:/.test(location.hash)?…`).
        private def self.value_end(bytes : Bytes, to : Int32, hi : Int32, every_argument : Bool) : Int32
          i = to
          choices = 0
          while i < hi
            case bytes[i]
            when '('.ord, '['.ord, '/'.ord
              i = bytes[i] == '/'.ord ? pattern_end(bytes, to, i, hi) : close_of(bytes, i, hi)
              next
            when ')'.ord, ']'.ord then return i
            when ','.ord          then return i unless every_argument
            when '\\'.ord, '?'.ord, ':'.ord
              choices += choice_at(bytes, i)
              return i if choices < 0
              i += 1 if bytes[i] == '\\'.ord
            end
            i += 1
          end
          hi
        end

        # 1 for the `?` of a choice at `i`, not that of `a?.b` or `a??b`, and -1 for a `:`.
        private def self.choice_at(bytes : Bytes, i : Int32) : Int32
          return -1 if bytes[i] == ':'.ord
          return 0 if bytes[i] != '?'.ord || (i > 0 && bytes[i - 1] == '?'.ord)
          case bytes[i + 1]?
          when '?'.ord then 0
          when '.'.ord then bytes[i + 2]?.try(&.unsafe_chr.ascii_number?) ? 1 : 0 # `a?.5:b`
          else              1
          end
        end

        # Just past the regex literal that starts with the `/` at `i`, or past the `/` of a division. The value it
        # stands in starts at `lo`.
        private def self.pattern_end(bytes : Bytes, lo : Int32, i : Int32, hi : Int32) : Int32
          before = skip_space_back(bytes, i, lo)
          return i + 1 unless before == lo || PATTERN_AFTER.includes?(bytes[before - 1]) || word_before?(bytes, lo, before, RETURN)
          listed = false # in a `[…]`, where a `/` ends nothing
          k = i + 1
          while k < hi
            case bytes[k]
            when '\\'.ord then k += 1
            when '['.ord  then listed = true
            when ']'.ord  then listed = false
            when '/'.ord  then return k + 1 unless listed
            end
            k += 1
          end
          i + 1
        end

        PATTERN_AFTER = "(,=:[!&|?{};+-*%^~<>".to_slice

        # The arguments of an arrow function called on the spot around the sink, whose value ends at
        # `hi`: `(e=>el.innerHTML=e)(location.hash)`, `(e=>eval(e))(location.hash)`.
        private def self.handed_in(bytes : Bytes, lo : Int32, from : Int32, hi : Int32, stop : Int32) : {Int32, Int32}?
          return nil unless hi < stop && bytes[hi] == ')'.ord && arrow_at(bytes, lo, from)
          k = skip_space(bytes, hi + 1, stop)
          k = skip_space(bytes, k + 1, stop) if k < stop && bytes[k] == ')'.ord # the sink's own
          return nil unless k < stop && bytes[k] == '('.ord
          {k + 1, {close_of(bytes, k, stop) - 1, k + 1}.max}
        end

        private def self.arrow_at(bytes : Bytes, lo : Int32, hi : Int32) : Int32?
          (lo...hi - 1).find { |k| bytes[k] == '='.ord && bytes[k + 1] == '>'.ord }
        end

        # A timer given a function runs that, not a string. An arrow behind a source is only a part of
        # the string (`"go("+location.hash.split("&").map(e=>+e)+")"`).
        private def self.function?(bytes : Bytes, sources : SourceIndex, to : Int32, hi : Int32) : Bool
          i = skip_space(bytes, to, hi)
          return true if bytes[i, word_end(bytes, i, hi) - i] == FUNCTION
          return true if JsScan.bound_function.matches?(Utf8.text(bytes[i, {hi - i, URL_PART_WINDOW}.min]))
          arrow = arrow_at(bytes, i, hi) || return false
          sources.none? { |(spans, _)| span_within?(spans, to, arrow) }
        end

        FUNCTION = "function".to_slice
        # `this.go.bind(this,location.hash)`, `$.proxy(this.go,this,…)`, `_.partial(go,…)`.
        class_getter bound_function : Regex { Utf8.tolerant(/\A(?:[\w$]+(?:\.[\w$#]+)*\.bind|(?:\$|jQuery)\.proxy|(?:_|lodash)\.partial(?:Right)?)\s*\(/) }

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

        # The same with what it is a member of: `this.win`.
        private def self.path_start(bytes : Bytes, stop : Int32, lo : Int32) : Int32
          while stop > lo && (bytes[stop - 1] == '.'.ord || ident_char?(bytes[stop - 1].unsafe_chr))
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
