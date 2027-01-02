require "./types"
require "./insertion_points"
require "./paired_rule"
require "./error_based_sqli"
require "./lfi_param_traversal"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Boolean-based blind SQL injection. Where `error_based_sqli` needs the backend to LEAK a
      # verbose parser diagnostic, this rule confirms an injection that produces NO error and NO
      # visible reflection — the classic blind case — by asking the endpoint a pair of questions
      # whose only difference is a SQL truth value.
      #
      # For each param it appends a breakout that keeps the statement valid but forces the injected
      # predicate TRUE (`… AND '1'='1`) and, separately, FALSE (`… AND '1'='2`). If the value is
      # concatenated into a SQL WHERE, the TRUE leg returns the SAME rows as the baseline (the extra
      # always-true clause is a no-op) while the FALSE leg returns a DIFFERENT page (typically empty
      # / "not found"). The tell is that differential BETWEEN the two probe legs — not probe-vs-
      # baseline, which `error_based_sqli` already covers and which a blind injection never trips.
      #
      # "The same page" is `Differential`'s question: a SimHash within the crawler's radius, which
      # tolerates a page that varies a little and sees "full vs empty", or an equal `Fuzz::Shape`
      # when both baselines had one, which sees a single missing row on a page of any size. The
      # payload's own echo (raw, HTML-escaped, percent-encoded or JSON-escaped) is taken out of the
      # body before the second one, so a results page that prints the search term still compares.
      #
      # Four false-positive guards stack (all but the second in `PairedRule`):
      #   * a SECOND identical baseline shows what of an answer can be compared. When the two have
      #     another status or error message (a rotating backend, a rate limiter) the whole flow
      #     DECLINES rather than reading its own jitter as a boolean oracle; when only the page
      #     varies (an A/B split, a random block), status and error message alone are compared.
      #   * the TRUE leg must match the baseline. That is what suppresses REFLECTION: an endpoint
      #     that echoes the payload renders the `AND '1'='1` text into its body, so the TRUE leg
      #     differs from the baseline and the param is skipped. An INERT param, whose legs are both
      #     unchanged, shows no difference in its FALSE leg and gets no further request. Only
      #     "TRUE == baseline AND FALSE != baseline" fires.
      #   * a FALSE leg answered 408/429/503/504 declines its pair. 404, 500 and 502 stay signals: a
      #     handler that crashes on an empty result is a 502 behind API Gateway, an ALB or nginx in
      #     front of a dying worker.
      #   * a candidate is asked twice more with other literals (`'3'='3` / `'3'='4`) and must answer
      #     the same way, since a search engine can rank on the literal `2`; and the captured request
      #     must still get its page under a URL no cache has seen.
      #
      # A confirmed blind injection is a stronger, more directly exploitable result than a single
      # error echo, so this reports Critical — outranking `error_based_sqli`'s High. Insertion
      # points come from the shared `InsertionPoints` model (query/form/json). The differential
      # reads BODIES, so HEAD is always out; by default GET only, widened to body-bearing methods
      # under `allow_unsafe` (manual per-flow scan / AGGRESSIVE), exactly like the sibling rules.
      class BooleanBlindSqli < PairedRule
        # Probe at most this many params per flow (enumeration order, across all locations). The
        # default keeps the automatic scan light-touch: a parameter that reaches no query costs one
        # request, one more when it is a number or a column, and for other text the quotes that
        # `error_based_sqli` asks about anyway. AGGRESSIVE raises both the cap and the breakout set
        # (`contexts`).
        MAX_PROBE_PARAMS            =  6
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # A value that may sit in SQL unquoted, where only `NUMERIC_CTX` lands.
        NUMERIC_VALUE = /\A-?\d+(?:\.\d+)?\z/

        # A parameter that names the column to sort by, by the end of its path (`sort[field]`,
        # `sortModel[0].colId`), and a value that is one.
        SORT_PARAM = /(?:\A|\.)(?:(?:sort|order)(?:[_-]?(?:by|field|col|column|key|on|prop|property))?|sort[_-]?name|ordering|sidx|(?:sort|order)\w{0,10}(?:\.\d{1,3})?\.(?:by|field|col|colid|column|key|property))\z/
        # And those that hold a list of columns, or a name of one or of a table.
        COLUMN_PARAMS = Set{"fields", "columns", "cols", "select", "group_by", "groupby", "col", "column", "table"}
        DIRECTION     = /\A(?:asc|desc)\z/i
        COLUMN        = /\A(?!(?:asc|desc)\z)[a-z_][\w.]{0,60}\z/i
        # `name desc`, `name:desc`, and the first of them alone
        SORTED      = /\A[a-z_][\w.]{0,60}(?:[^\w]|%[0-9a-f]{2})+(?:asc|desc)\z/i
        WORDS_APART = /\A[a-z_][\w.]{0,60}(?: |\+|%20)(?:asc|desc)\z/i
        # A parameter whose number goes behind LIMIT or OFFSET, where `AND 1=1` fits nowhere, and those
        # that name a column as often.
        PAGING_PARAMS = Set{"limit", "offset", "per_page", "perpage", "page_size", "pagesize", "rows", "skip", "take"} +
                        SIZE_PARAMS
        SIZE_PARAMS = Set{"size", "start", "top", "length"}
        # `{"price":1}`, `["name","asc"]`: a JSON parser skips a comment as well (Ruby's, Json.NET).
        DOCUMENT = /\A(?:[\[{]|%5B|%7B)/i

        # `1,2,3`, as it stands between the parentheses of an IN.
        NUMBERS = /\A\d+(?:(?:,|%2C)\d+)+\z/i

        UNSIGNED = /\A\d+(?:\.\d+)?\z/

        # A TRUE/FALSE pair, URL-encoded (wire-ready) so `InsertionPoints::Change` wraps it around the
        # param's raw value with no re-encode (the RAW strategy). `{a}` and `{b}` are the two numbers
        # compared: one digit in the true leg, two in the false one, others for each repeat. So a
        # reflected pair moves the body by a single token in BOTH legs, which the
        # TRUE-leg-matches-baseline guard rejects before the legs are ever compared to each other.
        # `echo` matches the decoded payload with any of the digits, as a page may print it. `broken`
        # is the false leg of a true one that compares nothing, and `line` puts the comment of that one behind
        # `--` once: what replaces `/*…*/` with a space and trims it reads the number in the other as well. The
        # empty comment on the next line keeps the line end from a server that trims the value, which would
        # leave the rest of the query behind the `--`. Not in front of the number, which `FROM stats_2024` and
        # a check of how the value begins (`parseInt(v) < 100`) want first.
        record Breakout, label : String, prefix : String, suffix : String, echo : Regex, broken : String = "", line : Bool = false do
          def truthy(round : Int32) : InsertionPoints::Change
            return InsertionPoints::Change.new(suffix: "--%20#{2 * round + 1}%0A%2F%2A%2A%2F") if line && round.odd?
            change(2 * round + 1, 2 * round + (broken.empty? ? 1 : 2))
          end

          # The odd one out for the raw `value`. `0/*3*/0/*3*/7` stands in for a broken comment behind a number
          # once: it parses nowhere either, and is the number itself to a filter that takes comments out, which
          # leaves `7*/2` of the other. Two zeros, since `SELECT TOP 0 7 id` is a query.
          def falsy(round : Int32, value : String) : InsertionPoints::Change
            if round.odd? && broken == BROKEN_COMMENT && UNSIGNED.matches?(value)
              return InsertionPoints::Change.new(prefix: "0%2F%2A#{2 * round + 1}%2A%2F" * 2)
            end
            change(2 * round + 1, 2 * round + 2, broken.presence)
          end

          def quoted? : Bool
            suffix.includes?("%27") || suffix.includes?("%22")
          end

          private def change(a : Int32, b : Int32, instead : String? = nil) : InsertionPoints::Change
            wire = {prefix, suffix}.map { |part| part.empty? ? part : (instead || part).sub("{a}", a).sub("{b}", b) }
            InsertionPoints::Change.new(prefix: wire[0], suffix: wire[1])
          end
        end

        # The spellings a page prints one payload byte in.
        private QUOTE  = %q((?:\\?'|&#0?39;|&#x27;|&apos;|%27|\\u0027))
        private DOUBLE = %q((?:\\?"|&#0?34;|&#x22;|&quot;|%22|\\u0022))
        private GAP    = %q((?: |\+|%20|&nbsp;))
        private EQUAL  = %q((?:=|%3D|&#0?61;|&#x3D;|\\u003d))
        private OPEN   = "(?:\\(|%28|&#0?40;|&#x28;)"
        private CLOSE  = "(?:\\)|%29|&#0?41;|&#x29;)"
        private SLASH  = %q((?:\\?/|%2F|&#0?47;|&#x2F;))
        private STAR   = %q((?:\*|%2A|&#0?42;|&#x2A;))
        private LINE   = %q((?:\r\n|\s|(?:\\r)?\\n|\\u000a|\\x0a|(?:%0D)?%0A|&#(?:10|x0?A);|<br ?/?>\s?))
        private EMPTY  = "(?:#{SLASH}#{STAR}#{STAR}#{SLASH})"

        # Single-quote STRING context: `' AND '1'='1` / `' AND '1'='2`. Asked of every parameter,
        # because quoted-string parameters (search, name/username lookups, filters) are the blind-
        # SQLi surface `error_based_sqli` most often misses: a break there frequently returns rows,
        # not a parser error, so the loud rule stays silent. A numeric-context value wrapped in this
        # breakout errors out (`42' AND '1'='1`), so the TRUE leg diverges from the baseline and the
        # pair declines — no false positive, just no coverage, which NUMERIC_CTX fills.
        STRING_CTX = Breakout.new("string", "", "%27%20and%20%27{a}%27%3D%27{b}",
          Utf8.tolerant(/#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[135]#{QUOTE}#{EQUAL}#{QUOTE}[1-6]/i))

        # LIKE '%…%' context: `%' AND '1%'='1` / `%' AND '1%'='2`. The usual shape of a search box,
        # where STRING_CTX cannot land: the `%'` the query itself appends closes the last literal,
        # so `'1'='1%'` is false and its TRUE leg returns nothing. By default a search box gets it, and
        # any other text.
        LIKE_CTX = Breakout.new("like", "", "%25%27%20and%20%27{a}%25%27%3D%27{b}",
          Utf8.tolerant(/(?:%25|%)#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[135](?:%25|%)#{QUOTE}#{EQUAL}#{QUOTE}[1-6]/i))

        # A string that is an argument or in a list: `LOWER('x') AND ('1'='1')`, `IN ('x') AND ('1'='1')`.
        # Behind the quotes, like the two around it.
        PAREN_CTX = Breakout.new("argument", "", "%27)%20and%20(%27{a}%27%3D%27{b}",
          Utf8.tolerant(/#{QUOTE}#{CLOSE}#{GAP}AND#{GAP}#{OPEN}#{QUOTE}[135]#{QUOTE}#{EQUAL}#{QUOTE}[1-6]/i))

        # A search box whose LIKE is one: `LIKE LOWER('%x%') AND ('1%'='1%')`.
        LIKE_PAREN_CTX = Breakout.new("like argument", "", "%25%27)%20and%20(%27{a}%25%27%3D%27{b}",
          Utf8.tolerant(/(?:%25|%)#{QUOTE}#{CLOSE}#{GAP}AND#{GAP}#{OPEN}#{QUOTE}[135](?:%25|%)#{QUOTE}#{EQUAL}#{QUOTE}[1-6]/i))

        # Double-quote STRING context: `" AND "1"="1` / `" AND "1"="2`, for the PHP that writes
        # `"… WHERE name = \"$name\""`. MySQL reads those as strings, and the single quotes of the pairs
        # above are then a part of the value. Few queries are written so, so it goes last, and only where
        # the quotes and the string pair leave it open (`barred?`).
        DOUBLE_CTX = Breakout.new("double quote", "", "%22%20and%20%22{a}%22%3D%22{b}",
          Utf8.tolerant(/#{DOUBLE}#{GAP}AND#{GAP}#{DOUBLE}[135]#{DOUBLE}#{EQUAL}#{DOUBLE}[1-6]/i))

        # NUMERIC context: ` AND 1=1` / ` AND 1=2`, for `id=42`-style parameters where the string
        # breakout above cannot land. By default only a value that is a number gets this second
        # pair: `WHERE id = alice` is no query an application runs. A number can sit in quotes too
        # (`WHERE zip = '42'`), so it adds to the string pair rather than replacing it.
        NUMERIC_CTX = Breakout.new("numeric", "", "%20and%20{a}%3D{b}",
          Utf8.tolerant(/#{GAP}AND#{GAP}[135]#{EQUAL}[1-6]/i))

        # A list inside IN (…): `1,2,3) AND (1=1`.
        LIST_CTX = Breakout.new("list", "", ")%20and%20({a}%3D{b}",
          Utf8.tolerant(/#{CLOSE}#{GAP}AND#{GAP}#{OPEN}[135]#{EQUAL}[1-6]/i))

        # ORDER BY context: `CASE WHEN 1=1 THEN name ELSE NULL END`, which sorts like `name` itself,
        # and with `1=2` like nothing. A column cannot be a bound parameter, so it is concatenated
        # more often than most, and no predicate can follow it.
        ORDER_CTX = Breakout.new("sort", "CASE%20WHEN%20{a}%3D{b}%20THEN%20", "%20ELSE%20NULL%20END",
          Utf8.tolerant(/CASE#{GAP}WHEN#{GAP}[135]#{EQUAL}[1-6]#{GAP}THEN#{GAP}|#{GAP}ELSE#{GAP}NULL#{GAP}END/i))

        # A sort DIRECTION, which is no value a bound parameter can hold either: `desc,(CASE WHEN 1=1 THEN 1
        # ELSE (SELECT 1 UNION SELECT 2) END)` sorts by a constant as well, and with `1=2` fails with
        # more rows than a value may have (SQLite alone takes the first).
        DIRECTION_CTX = Breakout.new("direction", "", "%2C(CASE%20WHEN%20{a}%3D{b}%20THEN%201%20ELSE%20(SELECT%201%20UNION%20SELECT%202)%20END)",
          Utf8.tolerant(/(?:,|%2C|&#0?44;)#{OPEN}CASE#{GAP}WHEN#{GAP}[135]#{EQUAL}[1-6]#{GAP}THEN#{GAP}1#{GAP}ELSE#{GAP}#{OPEN}SELECT#{GAP}1#{GAP}UNION#{GAP}SELECT#{GAP}2#{CLOSE}#{GAP}END#{CLOSE}/i))

        # Either leg, and what a minifier leaves of the false one.
        COMMENT_ECHO = Utf8.tolerant(/--#{GAP}[135](?:#{LINE}#{EMPTY}?|#{EMPTY})|0#{SLASH}#{STAR}[135]#{STAR}#{SLASH}|#{SLASH}#{STAR}[135](?:#{SLASH}[246]#{STAR}#{STAR}#{SLASH}|#{STAR}#{SLASH}#{STAR}#{SLASH}[246])|#{STAR}#{SLASH}[246]/i)

        # Any place outside quotes that no predicate fits (`LIMIT 5`, `ORDER BY name DESC`, a list of
        # columns): `/*1/2**/` is nothing to a SQL parser, and `/*1*/*/2` parses nowhere. Both begin
        # alike and are made of the same characters, so what reads a value up to its first odd one, splits
        # it at a slash, takes only its digits, or minds its length takes the two for one. It goes with the
        # two pairs above and does not replace them: a block list may name `/*`, and a handler may answer an
        # error with the very order that was asked for.
        COMMENT_CTX = Breakout.new("comment", "", "%2F%2A{a}%2F{b}%2A%2A%2F", COMMENT_ECHO, broken: BROKEN_COMMENT)
        # In front of `name:desc`, whose direction the server mostly picks itself.
        COMMENT_BEFORE_CTX = Breakout.new("comment before", "%2F%2A{a}%2F{b}%2A%2A%2F", "", COMMENT_ECHO, broken: BROKEN_COMMENT)
        BROKEN_COMMENT     = "%2F%2A{a}%2A%2F%2A%2F{b}"
        # Behind a number that a query more likely compares or stores.
        NUMBER_COMMENT_CTX = COMMENT_CTX.copy_with(line: true)

        def info : RuleInfo
          RuleInfo.new("sqli_boolean_based", "Boolean-based blind SQL injection",
            "Appends an always-true and an always-false SQL predicate to each parameter and each id in the path; flags " \
            "one whose true leg matches the baseline while its false leg diverges (blind " \
            "injection with no error and no reflection).",
            Category::ACTIVE)
        end

        # One request for the captured page and two per parameter that reaches no query (its quotes and
        # a false leg), one more for a number or two for a column; `PairedRule` has what a candidate adds. AGGRESSIVE
        # sends more (every breakout, ≤10 params) but the sub-tab annotation reports the default
        # posture, like the sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          segments = InsertionPoints::MAX_SEGMENTS
          2..PairedRule.most(4 * MAX_PROBE_PARAMS + 2 * segments, gates: MAX_PROBE_PARAMS + segments)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE, path: true) || return nil
          key_string(detail, s.method, s.path, slots, opts)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE, path: true) || return nil
          # Per param, one (false, true) pair per breakout, laid out CONTIGUOUSLY (`owners`).
          login = BooleanBlindSqli.login?(slots.reject(&.segment).map(&.name))
          asked = slots.flat_map { |slot| contexts(slot.name, slot.raw_value, opts.aggressive, login, slot.segment).map { |b| {slot, b} } }
          pair = ->(slot : InsertionPoints::Slot, b : Breakout, round : Int32) do
            {b.falsy(round, slot.raw_value.scrub), b.truthy(round)}.map { |change| InsertionPoints.build(detail, [{slot, change}]) }
          end
          pairs = asked.map { |(slot, b)| pair.call(slot, b, 0) }
          repeats = asked.flat_map { |(slot, b)| (1..REPEATS).map { |round| pair.call(slot, b, round) } }
          params = slots.map { |slot| Param.new(slot.place, slot.name, slot.raw_value) }
          gates = ErrorBasedSqli.quotes(detail, slots)
          Plan.new(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES), params,
            key_string(detail, s.method, s.path, slots, opts), paired_followups(detail, pairs, repeats, gates),
            shared: 1 + gates.size, again: 1 + gates.size)
        end

        # One gate per parameter, the quotes of `error_based_sqli`: behind them no query parses. They
        # speak for the LIKE pair of a parameter that is no search field, for the double quotes, which
        # few need, and for the comment behind a number, since every list has one and few concatenate it.
        # The other
        # pairs are asked in any case, since a handler that catches the error may answer with the very
        # page that was captured (`{"available":false}`), or takes the quotes out.
        private def gates(plan : Plan) : Int32
          plan.params.size
        end

        private def gate(plan : Plan, index : Int32) : Int32?
          owner, breakout = asked(plan)[index]? || return nil
          param = plan.params[owner]
          return owner if breakout.label.in?(DOUBLE_CTX.label, PAREN_CTX.label, LIKE_PAREN_CTX.label)
          owner if (!breakout.broken.empty? && numeric?(param.canary)) || (breakout.label == LIKE_CTX.label && !search?(param.name))
        end

        # Those of an id in the path are asked in any case. `sqli_error_based` has sent them, and where they
        # got another page, as an unknown id does, the like legs alone settle it.
        private def gate_asked?(plan : Plan, gate : Int32) : Bool
          super || plan.params[gate].location == InsertionPoints::PATH
        end

        # Every parameter's quotes say whether its value is looked up.
        private def teller(plan : Plan, index : Int32) : Int32?
          asked(plan)[index]?.try(&.[0])
        end

        # Neither the LIKE pair, the argument nor the double quotes are asked of what refuses the string pair as it did
        # the quotes. In a LIKE, or behind a double quote, that pair is a query that parses.
        # A number in double quotes is still compared as one (`"7' and '1'='2"` is 7), so there either leg
        # of the string pair finds what was captured.
        private def barred?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          return true if super
          label = asked(plan)[index][1].label
          owner = gate(plan, index) || return false
          return refused_number?(plan, results, owner) if label == COMMENT_CTX.label
          return false unless label.in?(LIKE_CTX.label, LIKE_PAREN_CTX.label, PAREN_CTX.label, DOUBLE_CTX.label)
          string = asked(plan).index { |(param, _)| param == owner } || return false
          return true if label == DOUBLE_CTX.label && numeric?(plan.params[owner].canary) && !even?(plan, results, string)
          validator?(plan, results[1 + owner]?, results[first_leg(plan, results, string)]?, label == DOUBLE_CTX.label ? BY_VALUE : REFUSALS)
        end

        # Whether a number with a predicate behind it was turned down just as the quotes were, before any
        # query. A comment is as well then. Not for a name that says LIMIT, where no predicate fits.
        private def refused_number?(plan : Plan, results : Array(Repeater::Result), owner : Int32) : Bool
          return false if PAGING_PARAMS.includes?(field(plan.params[owner].name))
          index = asked(plan).index { |(param, breakout)| param == owner && breakout.label == NUMERIC_CTX.label } || return false
          return false unless early?(results, plan, index) && (quotes = results[1 + owner]?)
          probe_status(quotes).in?(400, 403, 422) && validator?(plan, quotes, results[early_like(plan, index)]?)
        end

        private def one_param?(plan : Plan, pair : Int32, other : Int32) : Bool
          asked(plan)[pair][0] == asked(plan)[other][0]
        end

        private def quoted?(plan : Plan, index : Int32) : Bool
          asked(plan)[index][1].quoted?
        end

        # What a value with quotes in it is turned down with, by the handler or a filter in front of it. Not
        # 404, a query that found nothing, nor 500, which is what a handler makes of that too when it reads the
        # first row. A filter may know the single quote alone (`BY_VALUE`).
        REFUSALS = {400, 401, 403, 422}
        BY_VALUE = {400, 422}

        private def validator?(plan : Plan, quotes : Repeater::Result?, leg : Repeater::Result?, statuses = REFUSALS) : Bool
          return false unless quotes && leg && Evidence.complete?(quotes) && Evidence.complete?(leg)
          probe_status(quotes).in?(statuses) && !Differential::Baseline.moved?(page(plan, quotes), page(plan, leg))
        end

        # Fire a param when ANY of its breakouts shows TRUE≈baseline AND FALSE≉baseline both times.
        # One grouped Critical Detection per host.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          owner = asked(plan).map(&.[0])
          hits = confirmed(plan, results).uniq! { |pair| owner[pair] }
          return [] of Detection if hits.empty?
          names = hits.map { |pair| named(plan.params[owner[pair]]) }
          [Detection.new("sqli_boolean_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Boolean-based blind SQL injection (true/false differential)", Store::Severity::Critical,
            names.join(", ")[0, 120], detail.row.id, leg: unlike_leg(plan, hits.first))]
        rescue
          [] of Detection
        end

        # Single-response fallback (module facade / one-shot caller): the differential needs the
        # two baselines + the leg pairs, so one response alone declines. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The param, by index, and the breakout of each pair of the plan. A default plan has fewer pairs
        # than an AGGRESSIVE one, whatever its parameters are.
        private def asked(plan : Plan) : Array({Int32, Breakout})
          pairs = pair_count(plan)
          ASKED.fetch({plan.params, pairs}) do
            login = BooleanBlindSqli.login?(fields(plan))
            default, every = {false, true}.map do |aggressive|
              plan.params.each_with_index.flat_map { |(p, i)| contexts(p.name, p.canary, aggressive, login, p.location == InsertionPoints::PATH).map { |b| {i, b} } }.to_a
            end
            pairs == default.size ? default : every
          end
        end

        # Asked for several times a request. As many plans are under way as hosts are scanned at once.
        private ASKED = Recent({Array(Param), Int32?}, Array({Int32, Breakout})).new(8)

        # Every breakout's echo is taken out, not only the pair's own: the longer ones hold none of
        # the others, so this cannot touch the page.
        private def page(plan : Plan, result : Repeater::Result) : Differential::Page
          text = decoded_text(result)
          Differential.answer(probe_status(result), result.head, SILENT.fetch(text) { without_echo(text) })
        end

        private SILENT = Recent(String, String).new(8)

        private def without_echo(text : String) : String
          text = BooleanBlindSqli.without_quotes(text)
          return text unless ECHO.matches?(text)
          BREAKOUTS.reduce(text) { |rest, b| rest.gsub(b.echo, "") }
        end

        # What AGGRESSIVE asks of every parameter, and those that need a value of their kind (`fitted`).
        GENERAL   = [STRING_CTX, NUMERIC_CTX, LIKE_CTX, LIKE_PAREN_CTX, PAREN_CTX, DOUBLE_CTX]
        FITTED    = {"sort" => ORDER_CTX, "dir" => DIRECTION_CTX, "list" => LIST_CTX, "comment" => COMMENT_CTX, "before" => COMMENT_BEFORE_CTX}
        BREAKOUTS = GENERAL + FITTED.values

        # What every `echo` holds. PCRE looks for its first letters far faster than for the many
        # spellings of a quote that the patterns themselves start with.
        ECHO = Utf8.tolerant(/AND#{GAP}#{OPEN}?(?:#{QUOTE}|#{DOUBLE})?[135](?:%25|%)?(?:#{QUOTE}|#{DOUBLE})?#{EQUAL}|#{STAR}#{SLASH}|--#{GAP}[135]|CASE#{GAP}WHEN#{GAP}[135]/i)

        # The quotes of a gate, as a page prints them behind the value.
        GATE_ECHO = Utf8.tolerant(/#{QUOTE}(?:\\?"|&#0?34;|&#x22;|&quot;|%22|\\u0022)/i)

        # `text` without them, for each rule that has those gates.
        def self.without_quotes(text : String) : String
          UNQUOTED.fetch(text) { GATE_ECHO.matches?(text) ? text.gsub(GATE_ECHO, "") : text }
        end

        private UNQUOTED = Recent(String, String).new(8)

        # Whether these are the fields of a login, which counts its failures and compares with `=`.
        def self.login?(names : Array(String)) : Bool
          names.any? { |name| PASSWORD.matches?(name.scrub) }
        end

        PASSWORD = /(?:pass(?:word|wd|phrase|code)?|pwd|(?:\A|[^a-z])(?:pin|otp))\]?\z/i

        private def search?(name : String) : Bool
          LfiParamTraversal.search?(field(name), name)
        end

        # The last part of a name that is a path (a JSON value's, `filter[name]`).
        private def field(name : String) : String
          dotted(name).rpartition('.')[2]
        end

        private def dotted(name : String) : String
          name.scrub.downcase.gsub(/(?:%5b|[\[\].]|%5d)++/, ".").rchop('.')
        end

        # The breakouts one param gets, by its name and its captured value as spelled.
        private def contexts(name : String, raw_value : String, aggressive : Bool, login : Bool, segment : Bool) : Array(Breakout)
          return in_path(raw_value) if segment
          fitted = fitted(dotted(name), raw_value.scrub)
          if aggressive
            comment = fitted.empty? && !login && numeric?(raw_value)
            return GENERAL + (comment ? [NUMBER_COMMENT_CTX] : fitted)
          end
          # No query compares anything with `desc`.
          return fitted if fitted.includes?(DIRECTION_CTX)
          return [STRING_CTX, LIKE_CTX, LIKE_PAREN_CTX, DOUBLE_CTX] if fitted.empty? && search?(name)
          return numbers(fitted, login) if numeric?(raw_value) && !paging?(field(name))
          fitted.empty? ? words(raw_value, login) : [STRING_CTX] + fitted
        end

        # An id in the path is compared with `=`, and what an aggressive scan asks besides is often the name of
        # the route. The comments need a slash, which most servers refuse there.
        private def in_path(raw_value : String) : Array(Breakout)
          numeric?(raw_value) ? [STRING_CTX, NUMERIC_CTX] : [STRING_CTX]
        end

        # A filter by a part of a name goes by the name of its column (`?title=lamp`).
        private def words(raw_value : String, login : Bool) : Array(Breakout)
          return [STRING_CTX] if login
          return [STRING_CTX, LIKE_CTX] if raw_value.empty?
          TYPED_VALUE.matches?(raw_value.scrub) ? [STRING_CTX, PAREN_CTX, DOUBLE_CTX] : [STRING_CTX, LIKE_CTX, PAREN_CTX, DOUBLE_CTX]
        end

        # The breakouts of a number. A login counts its failures, so it gets no pair that needs the quotes
        # asked first. The comment is for a number that stands where no predicate fits (`VALUES (5, …)`,
        # `BETWEEN 5 AND`, `LIMIT 5` by a name of its own).
        private def numbers(fitted : Array(Breakout), login : Bool) : Array(Breakout)
          [STRING_CTX, NUMERIC_CTX] + (fitted.empty? && !login ? [NUMBER_COMMENT_CTX, DOUBLE_CTX] : fitted)
        end

        private def fitted(path : String, value : String) : Array(Breakout)
          return [DIRECTION_CTX, COMMENT_CTX] if DIRECTION.matches?(value)
          return [LIST_CTX] if NUMBERS.matches?(value)
          key = path.rpartition('.')[2]
          return PAGING_PARAMS.includes?(key) ? [COMMENT_CTX] : [] of Breakout if NUMERIC_VALUE.matches?(value)
          return [] of Breakout if value.empty? || DOCUMENT.matches?(value)
          sort = SORT_PARAM.matches?(path)
          sort || COLUMN_PARAMS.includes?(key) ? columns(value, sort) : [] of Breakout
        end

        # The breakouts of a value that names a column or more, in a sort field or a list.
        private def columns(value : String, sort : Bool) : Array(Breakout)
          return [DIRECTION_CTX, COMMENT_BEFORE_CTX] if sort && WORDS_APART.matches?(value)
          return [COMMENT_BEFORE_CTX] if SORTED.matches?(value)
          sort && COLUMN.matches?(value) ? [ORDER_CTX, COMMENT_CTX] : [COMMENT_CTX]
        end

        # Whether its number stands behind LIMIT or OFFSET and nowhere else.
        private def paging?(key : String) : Bool
          PAGING_PARAMS.includes?(key) && !SIZE_PARAMS.includes?(key)
        end

        private def numeric?(raw_value : String) : Bool
          NUMERIC_VALUE.matches?(raw_value.scrub)
        end

        # Suffix with |aggr under aggressive opts: aggressive adds breakouts, so the
        # ACTIVE↔AGGRESSIVE backfill re-arm must not suppress an already-seen surface before the
        # wider breakouts run. By default `|num`, `|list` and the like name the params that get a pair for their
        # value, so an earlier `?id=alice` does not stand for a later `?id=42`.
        private def key_string(detail : Store::FlowDetail, method : String, path : String,
                               slots : Array(InsertionPoints::Slot), opts : Options) : String
          key = InsertionPoints.dedup_key("sqli_boolean_based", detail, method, path, slots)
          return "#{key}|aggr" if opts.aggressive
          {"num" => NUMERIC_CTX}.merge(FITTED).each do |tag, wanted|
            names = slots.select { |s| contexts(s.name, s.raw_value, false, false, s.segment).any? { |b| b.label == wanted.label } }
              .map { |s| s.segment ? "#{s.index}@#{InsertionPoints::PATH}" : s.name }.sort!
            key += "|#{tag}:#{names.join(',')}" unless names.empty?
          end
          key
        end
      end
    end
  end
end
