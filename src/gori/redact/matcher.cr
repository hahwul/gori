require "json"
require "uri"
require "../media_type"
require "../params"
require "../plural"

module Gori
  module Redact
    # A `Profile` compiled once into the form the walk actually needs — downcased name sets,
    # parsed JSON Pointers, compiled regexes — plus the body engine that uses them.
    #
    # Compiled rather than re-derived per body because an export runs this over both sides of
    # every flow in a HAR, and because a regex an operator typed can be INVALID: compiling up
    # front turns that into one reported sentence (`pattern_errors`) instead of an exception
    # from the middle of a document, or worse, a silently skipped rule.
    class Matcher
      getter profile : Profile

      # Regex sources in the profile that would not compile, as `"<source>: <reason>"`. A
      # surface reports these beside the export rather than aborting it: the rest of the
      # profile is still doing its job, and an operator who mistyped one pattern should get
      # the other four applied and be told which one is dead.
      getter pattern_errors : Array(String)

      # Field/key names, downcased for case-insensitive matching. A JSON member name is
      # case-SENSITIVE in the format and a form key is case-sensitive on the wire, but the
      # question this profile asks ("is this the password field?") is not: an API that spells
      # it `Password` is the same disclosure as one that spells it `password`, and an operator
      # writing a profile should not have to guess which the target chose.
      @fields : Hash(String, String)
      @form : Hash(String, String)

      # Each pointer as its RFC 6901 tokens, unescaped. See `Profile` for the `-` token.
      @pointers : Array({Array(String), String})

      # `{regex, rule label}` — the profile's own patterns, then the built-ins.
      @patterns : Array({Regex, String})

      def initialize(@profile : Profile)
        @pattern_errors = [] of String
        @fields = name_set(@profile.json_fields, "json field")
        @form = name_set(@profile.form_keys, "form key")
        @pointers = [] of {Array(String), String}
        @profile.json_pointers.each do |p|
          next if p.strip.empty?
          @pointers << {Matcher.pointer_tokens(p.strip), p.strip}
        end
        @patterns = [] of {Regex, String}
        @profile.patterns.each do |src|
          next if src.strip.empty?
          # `\C` matches one code UNIT, so a match can end inside a multibyte character. That
          # breaks what `replace_all`'s NO_UTF_CHECK rests on (every boundary on a character),
          # and a PCRE2 build without JIT would accept it. Refused like a pattern that fails to
          # compile.
          if Matcher.single_code_unit?(src)
            @pattern_errors << "#{src}: \\C (a single code unit) can split a character and is not supported"
            next
          end
          begin
            @patterns << {Regex.new(src, Regex::Options::IGNORE_CASE), "pattern #{src}"}
          rescue ex
            @pattern_errors << "#{src}: #{ex.message}"
          end
        end
        BUILTIN_PATTERNS.each { |(rx, label)| @patterns << {rx, label} }
        @text_rules = build_text_rules
      end

      # A name that is not UTF-8 stays in the set — `a%FF` form-decodes to one, so the
      # structural walk can still match it — but `build_text_rules` leaves it out, because
      # `Regex.new` raises on such a source. That gap is reported like a pattern that failed
      # to compile.
      private def name_set(names : Array(String), kind : String) : Hash(String, String)
        set = {} of String => String
        names.each do |f|
          next if f.strip.empty?
          unless f.valid_encoding?
            @pattern_errors << "#{kind} #{f.inspect} is not valid UTF-8, so the text fallback for unparsed bodies cannot match it"
          end
          set[f.strip.downcase] = f
        end
        set
      end

      # Whether `src` spells the `\C` escape: a `C` after an odd run of backslashes (an even
      # run is escaped backslashes followed by a literal `C`).
      def self.single_code_unit?(src : String) : Bool
        run = 0
        src.each_byte do |b|
          return true if b == 'C'.ord && run.odd?
          run = b == '\\'.ord ? run + 1 : 0
        end
        false
      end

      # The derived name=value / "name": "value" regexes — how a profile's FIELD NAMES keep
      # working over a body that could not be parsed. Built here so the fallback pass is one
      # `gsub` per shape rather than one per configured name.
      @text_rules : Array({Regex, String})

      # --- the engine --------------------------------------------------------

      # Sanitize one entity body. `content_type` is the message's Content-Type value (nil when
      # the head carried none, which is normal for a hand-authored Repeater request).
      #
      # Never raises on the body's account: an unparseable document falls back, an
      # unsanitizable one is withheld whole, and either way the caller gets a `Result` it can
      # print. The one exception it CAN propagate is `Redact::SaltMissing`, which is a
      # configuration fault, not a property of these bytes.
      #
      # The UTF-8 gate below is load-bearing, not tidiness: PCRE2 RAISES on the first illegal
      # byte rather than declining to match, and that exception out of a copy action or an
      # export is the exact crash shape this tree keeps finding.
      def body(bytes : Bytes?, content_type : String? = nil) : Result
        return Result.new(text: "", hits: [] of Hit, shape: Shape::Empty) if bytes.nil? || bytes.empty?
        if MediaType.multipart?(content_type)
          return withheld(bytes.size, Shape::Multipart,
            "a multipart body is withheld whole: gori does not split its parts yet, " \
            "so it cannot tell an uploaded file from a form field")
        end
        text = String.new(bytes)
        unless text.valid_encoding?
          # Worded for a WebSocket frame payload as much as for an entity body: `value` is this
          # same gate (see below), so one sentence has to cover both.
          return withheld(bytes.size, Shape::Binary,
            "not valid UTF-8, so it is withheld whole: there is no text to inspect, and " \
            "nothing here can say what it holds")
        end
        if json_shaped?(text, content_type)
          json(text)
        elsif MediaType.form_urlencoded?(content_type)
          form(text)
        else
          plain(text)
        end
      end

      # The same engine over a string that is not an entity body — a WebSocket frame payload, a
      # rendered transcript, a note.
      #
      # Deliberately `body` and not a second gate of its own: with no Content-Type there is no
      # multipart and no form to detect, so "sanitize this string" and "sanitize this body
      # whose type nothing declared" are the same question — and two entry points that answer
      # it separately is how `Wire.ws_messages` and the Repeater's copy menu ended up
      # sanitizing the identical kind of payload down two paths. A size cap or a new sniff
      # added to the gate now applies to both by construction.
      def value(text : String) : Result
        body(text.to_slice, nil)
      end

      # One NAMED value from outside a body — a query, header or form parameter that an export
      # prints as an example (the OpenAPI export, #1241). `body` redacts entity bodies only and
      # `Wire` says the request line is a separate axis; this is that axis, for a caller that
      # already split the value from its name.
      #
      # Both name lists apply: a query string is form-encoded, and an API that calls a secret
      # `token` in its JSON calls it `token` in its query too. Then the value rules (the
      # profile's patterns and the built-in credential shapes), as for a form value.
      def named_value(name : String, value : String, hits : Array(Hit)) : String
        # A value with one invalid byte would skip the value rules entirely (they refuse to
        # scan it) and print whole — a JWT with `%FF` after it included. It is printed scrubbed
        # anyway, so the rules scan exactly what will be printed.
        value = value.scrub
        if rule = named_rule(name)
          ph = Redact.placeholder(value)
          hits << Hit.new(name, rule, ph)
          return ph
        end
        apply_text_rules(value, name, hits, values_only: true)
      end

      # One value of a JSON document shown apart from it, at `path`: its RFC 6901 tokens, each
      # with whether it indexes an array. Hidden when the profile claims the value or anything
      # that holds it, as `body` hides them together.
      def value_at(path : Array({String, Bool}), value : String) : String
        claimed = (1..path.size).any? do |n|
          name, array = path[n - 1]
          match(path.first(n), array ? nil : name)
        end
        claimed ? Redact.placeholder(value) : value(value).text
      end

      # Does the profile name this field or form key (case-insensitively)? For a caller deciding
      # whether a value filed UNDER that name may be shown at all — a path id after `/ssn/`.
      def named?(name : String) : Bool
        !named_rule(name).nil?
      end

      # The rule that names this parameter, by its whole name or its bracket leaf — a query or
      # form parameter nests as `user[passcode]` / `filter[sid]`, and a profile lists the leaf.
      # The same two lookups `redact_form_pair` makes for a form body (#1265).
      private def named_rule(name : String) : String?
        key = name.strip.downcase
        leaf = Params.bracket_leaf(key)
        {key, leaf}.each do |k|
          @form[k]?.try { |cfg| return "form_key #{cfg}" }
          @fields[k]?.try { |cfg| return "json_field #{cfg}" }
        end
        nil
      end

      # --- shapes ------------------------------------------------------------

      # Is this worth handing to the JSON parser? The Content-Type when there is one, and the
      # first non-space byte when there is not — a stored flow, an imported request or a
      # hand-authored Repeater body frequently declares nothing, and refusing to sniff would
      # drop those bodies to the text pass, which cannot see structure.
      private def json_shaped?(text : String, content_type : String?) : Bool
        return true if MediaType.json?(content_type)
        # A DECLARED type that is not JSON is believed: sniffing past it would hand the JSON
        # parser a `text/html` page that happens to open with `{`.
        return false if MediaType.essence(content_type)
        c = text.each_char.find { |ch| !ch.whitespace? }
        c == '{' || c == '['
      end

      private def json(text : String) : Result
        parsed = begin
          JSON.parse(text)
        rescue JSON::ParseException
          # The body SAYS it is JSON (or looks it) and is not — truncated at the capture cap,
          # JSONP-wrapped, an error page served with the wrong type. Structure is exactly what
          # is unavailable, so this is the case the conservative text pass exists for.
          return plain(text, fell_back: true)
        end
        hits = [] of Hit
        clean = JSON.build do |j|
          walk(j, parsed, [] of {String, Bool}, nil, hits)
        end
        Result.new(text: clean, hits: hits, shape: Shape::Json)
      end

      private def form(text : String) : Result
        hits = [] of Hit
        clean = text.split('&').map { |pair| redact_form_pair(pair, hits) }.join('&')
        Result.new(text: clean, hits: hits, shape: Shape::Form)
      end

      # The conservative pass: the profile's own patterns, the built-in credential shapes, and
      # the profile's FIELD NAMES re-expressed as `"name": "value"` / `name=value` text rules
      # so a profile keeps meaning something over a body whose structure is gone.
      private def plain(text : String, fell_back : Bool = false) : Result
        hits = [] of Hit
        clean = apply_text_rules(text, "body", hits)
        Result.new(text: clean, hits: hits, shape: Shape::Text, fell_back: fell_back)
      end

      private def withheld(size : Int32, shape : Shape, why : String) : Result
        note = "[REDACTED: #{Gori.plural(size, "byte")} withheld — #{why}]"
        # One hit, because the count a surface reports is "how many values did not travel" and
        # a withheld body is the whole of them. `path` is the body itself; there is no finer
        # location to give, which is the point.
        Result.new(text: note, hits: [Hit.new("body", "withheld", note)], shape: shape)
      end

      # --- the JSON walk -----------------------------------------------------

      # Rebuild the document, replacing what matches. `tokens` is the RFC 6901 path to the
      # value being written, each with whether it indexes an ARRAY (the `-` wildcard's test);
      # `name` is the object member name when this value is one, and nil for an array element
      # or the root.
      #
      # Rebuilt rather than patched in place, so the output is always well-formed JSON — which
      # also means a sanitized JSON body carries gori's whitespace and key order, not the
      # origin's. That is a real difference from the captured bytes and it is stated in the
      # docs; a body whose EXACT framing matters is what `--no-redact` and the untouched store
      # are for.
      private def walk(j : JSON::Builder, any : JSON::Any, tokens : Array({String, Bool}),
                       name : String?, hits : Array(Hit)) : Nil
        if rule = match(tokens, name)
          literal = literal_of(any)
          ph = Redact.placeholder(literal)
          hits << Hit.new(Matcher.pointer_string(tokens), rule, ph)
          j.string ph
          return
        end
        case raw = any.raw
        when Hash(String, JSON::Any)
          j.object do
            raw.each do |k, v|
              j.field(k) do
                tokens << {k, false}
                walk(j, v, tokens, k, hits)
                tokens.pop
              end
            end
          end
        when Array(JSON::Any)
          j.array do
            raw.each_with_index do |v, i|
              tokens << {i.to_s, true}
              walk(j, v, tokens, nil, hits)
              tokens.pop
            end
          end
        when String
          # A string LEAF is where a pattern can still find something the names missed — a JWT
          # under a member nobody thought to list is the motivating case.
          # The pointer is spelled only for a hit: most leaves have none.
          before = hits.size
          clean = apply_text_rules(raw, "", hits, values_only: true)
          if hits.size > before
            path = Matcher.pointer_string(tokens)
            (before...hits.size).each { |i| hits[i] = hits[i].copy_with(path: path) }
          end
          j.string clean
        when Nil
          j.null
        when Bool
          j.bool raw
        when Int64
          j.number raw
        when Float64
          j.number raw
        else
          # JSON::Any carries nothing else; emit it as text rather than dropping it.
          j.string raw.to_s
        end
      end

      # Which profile entry, if any, claims the value at `tokens`. Field names are checked
      # first because they are the common case and cheaper.
      private def match(tokens : Array({String, Bool}), name : String?) : String?
        if name && (cfg = @fields[name.downcase]?)
          return "json_field #{cfg}"
        end
        @pointers.each do |(want, src)|
          return "json_pointer #{src}" if pointer_match?(want, tokens)
        end
        nil
      end

      private def pointer_match?(want : Array(String), tokens : Array({String, Bool})) : Bool
        return false unless want.size == tokens.size
        want.each_with_index do |tok, i|
          got, array = tokens[i]
          next if tok == "-" && array # the array wildcard; see `Profile`
          return false unless tok == got
        end
        true
      end

      # The string a matched value's tag is derived from. A container hashes its COMPACT JSON,
      # so two identical sub-objects correlate the way two identical strings do.
      private def literal_of(any : JSON::Any) : String
        case raw = any.raw
        when String then raw
        when Nil    then ""
        else             any.to_json
        end
      end

      # --- forms -------------------------------------------------------------

      # One `k=v` segment. Everything that is not a matched value survives byte-for-byte,
      # including a segment with no `=` at all and the empty segments a `&&` leaves behind.
      #
      # The placeholder is percent-encoded on the way back in, so a sanitized form body is
      # still a valid form body (it decodes to the canonical `[REDACTED:…]`).
      private def redact_form_pair(pair : String, hits : Array(Hit)) : String
        eq = pair.index('=')
        return pair unless eq
        key_raw = pair[0...eq]
        val_raw = pair[(eq + 1)..]
        key = Matcher.form_decode(key_raw)
        value = Matcher.form_decode(val_raw)
        leaf = Params.bracket_leaf(key)
        if cfg = @form[key.downcase]? || @form[leaf.downcase]?
          ph = Redact.placeholder(value)
          hits << Hit.new(key, "form_key #{cfg}", ph)
          return "#{key_raw}=#{URI.encode_www_form(ph)}"
        end
        cleaned = apply_text_rules(value, key, hits, values_only: true)
        cleaned == value ? pair : "#{key_raw}=#{URI.encode_www_form(cleaned)}"
      end

      # A form value that is not valid percent-encoding is taken literally rather than dropped:
      # the point is to recognise a key, and a malformed body is exactly when redaction matters.
      def self.form_decode(s : String) : String
        URI.decode_www_form(s)
      rescue
        s
      end

      # --- text rules --------------------------------------------------------

      # `values_only` runs only the rules that target a VALUE (the profile's patterns and the
      # built-in shapes), skipping the derived `name: value` rules — inside a JSON string leaf
      # or a decoded form value there is no `name:` pair left to find, and running them there
      # would match a quoted fragment of prose.
      private def apply_text_rules(text : String, path : String, hits : Array(Hit),
                                   values_only : Bool = false) : String
        # The last line of defence for the regex engine. Every ENTRY point already gates on
        # UTF-8, but a value two steps in does not: percent-decoding a form field can turn a
        # valid body into an invalid string (`%FF`), and PCRE2 RAISES on the first illegal byte
        # rather than declining to match. A value gori cannot scan is left exactly as it is —
        # no rule named it, so this changes nothing about what a profile covers.
        return text unless text.valid_encoding?
        clean = text
        before = hits.size
        rules = values_only ? @patterns : (@text_rules + @patterns)
        begin
          rules.each { |(rx, rule)| clean = replace_all(clean, rx, rule, path, hits) }
        rescue Regex::Error
          # PCRE2 raises rather than declining when a match outgrows its JIT stack — a ~100 KB
          # run of `\n` escapes after `"token":"` does it to the json_field fallback. A rule that
          # could not finish scanning may have left a secret in place, so the value is withheld
          # whole (fail closed) instead of failing the copy, export or MCP read around it — and
          # the earlier rules' hits go with it, since their placeholders are not in the output.
          clean = "[REDACTED: #{Gori.plural(text.bytesize, "byte")} withheld — too complex to scan]"
          hits.truncate(0, before)
          hits << Hit.new(path, "withheld", clean)
        end
        clean
      end

      # Replace every match of `rx`, taking capture group 1 when the pattern has one and the
      # whole match when it does not (see `Profile#patterns`).
      #
      # Hand-rolled rather than `gsub`, because a block-form gsub only hands back the matched
      # TEXT and rebuilding "the match with its group replaced" from that re-finds the group by
      # value — which picks the wrong occurrence whenever the context around it repeats the
      # secret. Offsets cannot be wrong that way.
      #
      # Every offset here is a BYTE offset. `Regex#match(text, pos)`, `MatchData#begin` and
      # `String#[a...b]` all count characters, and on a non-ASCII string each one walks from
      # the start to find its byte — per match, so a 1 MB Korean JSON body with 4000 secrets took
      # 9.2 s. The byte forms below are O(1) each and produce the identical string.
      #
      # `NO_UTF_CHECK` skips PCRE2's whole-subject validation on every call, which is safe ONLY
      # because `apply_text_rules` returns early unless `text.valid_encoding?`, and everything
      # this method builds stays valid: in UTF mode PCRE2 match boundaries always fall on
      # character boundaries, the zero-width step below advances by a whole character, and a
      # placeholder is ASCII. So the next rule's input is valid too. Do not call this on a
      # string that has not passed that gate — NO_UTF_CHECK on invalid UTF-8 is undefined.
      private def replace_all(text : String, rx : Regex, rule : String, path : String,
                              hits : Array(Hit)) : String
        md = rx.match_at_byte_index(text, 0, options: Regex::MatchOptions::NO_UTF_CHECK)
        return text unless md
        bytes = text.to_slice
        clean = String::Builder.new(text.bytesize)
        pos = 0
        while md
          # `md.begin(1)` RAISES for a group that did not participate, so the group is chosen
          # by asking whether it captured anything at all, never by the pattern's shape.
          group = md[1]?.nil? ? 0 : 1
          start = md.byte_begin(group)
          stop = md.byte_end(group)
          whole_end = md.byte_end(0)
          before = pos
          # A group inside a lookaround can reach outside the whole match: back past the
          # cursor (`(?<=(ab))a`, where the previous match already copied part of it) or on
          # past `whole_end` (`key(?==(\w+))`). Replace only what has not been written yet, and
          # move the cursor past the group so the tail copy cannot write the secret back out.
          emitted_to = whole_end
          if stop <= start || stop <= before # `<=`: a `\K` in a lookaround can report start past stop
            # A zero-width GROUP (or one already written out) has nothing to replace; copy the
            # match through rather than minting a placeholder for the empty string.
            clean.write bytes[before, whole_end - before]
          else
            from = Math.max(start, before)
            clean.write bytes[before, from - before]
            ph = Redact.placeholder(text.byte_slice(start, stop - start))
            hits << Hit.new(path, rule, ph)
            clean << ph
            if whole_end > stop
              clean.write bytes[stop, whole_end - stop]
            else
              emitted_to = stop
            end
          end
          if emitted_to > before
            pos = emitted_to
          else
            # A zero-width WHOLE match (`x*` against `y`) leaves the cursor where it was, so the
            # same empty match would be found forever. Step one CHARACTER (not one byte: that
            # would land inside a multibyte char) — and COPY it, which the branch above could
            # not: skipping without copying silently deletes a character of the operator's
            # evidence at every such position.
            if before < bytes.size
              width = Char::Reader.new(text, pos: before).current_char_width
              clean.write bytes[before, width]
              pos = before + width
            else
              pos = before + 1
            end
          end
          break if pos > bytes.size
          md = rx.match_at_byte_index(text, pos, options: Regex::MatchOptions::NO_UTF_CHECK)
        end
        clean.write bytes[pos, bytes.size - pos] if pos <= bytes.size
        clean.to_s
      end

      # The profile's field/key names, re-expressed as text rules for the fallback pass. One
      # alternation per shape rather than one regex per name: a broad profile carries ~50
      # names, and 100 passes over a multi-MiB body is the difference between an export and a
      # hang.
      private def build_text_rules : Array({Regex, String})
        rules = [] of {Regex, String}
        fields = @fields.keys.select(&.valid_encoding?)
        unless fields.empty?
          alt = fields.map { |k| Regex.escape(k) }.join('|')
          # `"name" : "value"`, with backslash escapes inside the value kept whole — and the
          # closing quote OPTIONAL at end of subject. That last part is not a nicety: this rule
          # runs over bodies that are truncated (a capture cut at the cap, an MCP projection cut
          # at its 64 KB display cap), and requiring the close meant a secret cut mid-value was
          # the one thing the fallback could not see.
          rules << {Regex.new("\"(?:#{alt})\"\\s*:\\s*\"((?:[^\"\\\\]++|\\\\.)*)(?:\"|\\z)",
            Regex::Options::IGNORE_CASE), "json_field (text fallback)"}
          # The same names holding a NON-string value, which the parsed path redacts whole and
          # the rule above cannot see: a bare scalar (`"pin":1234`, a 24-digit id that is past
          # Int64 and is itself why the parse failed) and an object or array, taken through its
          # matching close by recursion (`(?&c)`), or to end of subject when the body was cut
          # inside it. Strings inside the container are skipped whole so a `}` in one does not
          # end it early. A container nested past PCRE2's stack raises, which
          # `apply_text_rules` turns into withholding the value: fail closed.
          rules << {Regex.new("\"(?:#{alt})\"\\s*:\\s*(" \
                              "(?<c>[{\\[](?:[^{}\\[\\]\"]++|\"(?:[^\"\\\\]++|\\\\.?)*+(?:\"|\\z)|(?&c))*+(?:[}\\]]|\\z))" \
                              "|[^\\s,{}\\[\\]\"]++)",
            Regex::Options::IGNORE_CASE | Regex::Options::DOTALL), "json_field (text fallback)"}
        end
        form = @form.keys.select(&.valid_encoding?)
        unless form.empty?
          alt = form.map { |k| Regex.escape(k) }.join('|')
          # `name=value` as it appears in a query string, a form body or a cookie run.
          rules << {Regex.new("(?:\\A|[&?;\\s])(?:#{alt})=([^&;\\s\"']*)",
            Regex::Options::IGNORE_CASE), "form_key (text fallback)"}
        end
        rules
      end

      # --- RFC 6901 ----------------------------------------------------------

      # `/a/b~1c` → `["a", "b/c"]`. A pointer that does not start with `/` is taken as if it
      # did, because that is what an operator means by `data/token` and refusing it would be a
      # silent no-op rule.
      #
      # `""` is the whole document (RFC 6901 §5) and `"/"` is the member whose key is the empty
      # string — NOT the document. Both spellings reach here only from a hand-written profile,
      # and reading the second as the first would replace an entire body for a rule that names
      # one oddly-keyed field.
      def self.pointer_tokens(pointer : String) : Array(String)
        return [] of String if pointer.empty?
        s = pointer.starts_with?('/') ? pointer[1..] : pointer
        s.split('/').map(&.gsub("~1", "/").gsub("~0", "~"))
      end

      # A `Hit` keeps its pointer, and the body picks the member names in it, so it is cut here.
      MAX_POINTER = 1024

      def self.pointer_string(tokens : Array({String, Bool})) : String
        return "" if tokens.empty?
        String.build do |io|
          tokens.each do |(t, _)|
            room = MAX_POINTER - io.bytesize
            io << '/' << t.byte_slice(0, room).scrub("").gsub("~", "~0").gsub("/", "~1") if room > 0
            next if t.bytesize <= room
            io << '…'
            break
          end
        end
      end
    end
  end
end
