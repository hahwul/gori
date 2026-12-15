require "uri"
require "../../raw_json"
require "../../ascii_bytes"
require "./rule"

module Gori
  module Probe
    module Passive
      # A request parameter whose value is a whole SQL statement (category "infoleak"). A client
      # that sends `SELECT … FROM …` is asking the server to run SQL it wrote, so anyone can edit
      # the statement. This is the design flaw itself, read from one request, not an injection
      # test, and the statement also hands every client the table and column names.
      #
      # Signals, all required:
      #   * a query parameter, an urlencoded form field, or a JSON string value (at any depth)
      #     whose value, percent-decoded once more if it still holds an escape, opens with a
      #     statement keyword after whitespace;
      #   * the statement's structure, keywords in order: `SELECT <columns> FROM <table>`,
      #     `INSERT INTO <table> … VALUES (` / `SELECT` / `SET col =`, `UPDATE <table> SET col =`,
      #     `DELETE FROM <table>`, or `WITH name AS (SELECT`;
      #   * one mark no English sentence makes: for SELECT a `*`, a column list, a function call,
      #     a qualified, underscored or quoted name, a trailing `;`, or a WHERE with a comparison,
      #     a JOIN, ORDER/GROUP BY or LIMIT; for DELETE a WHERE with a comparison, a `;`, or such
      #     a table name. INSERT and UPDATE carry theirs in their structure.
      #
      # Refused look-alikes: prose that opens with a keyword ("Select a plan from the list",
      # "Delete from my account"), a sentence with SQL words in the middle, a search for
      # "update", a GraphQL document, a JSON filter DSL whose KEYS are `select`/`from`, a SQL
      # word in a parameter NAME, and a Base64 or hex blob. Evidence is the parameter name and
      # the leading keyword, never the statement.
      #
      # Known FNs: a bare `SELECT name FROM users` (the shape of "Select one from below"), a
      # statement after a leading comment, a keyword escaped past its first letter
      # (`%53%45LECT`, JSON `\u0053ELECT`), a JSON statement behind more than 64 other strings
      # holding the same keyword fragment (`selected`, `deleted`), and multipart bodies. A database console
      # (phpMyAdmin, Redash, Metabase) that sends SQL by design is a true hit of this
      # definition, and is dismissed as accepted by design.
      class SqlInParam < Rule
        def info : RuleInfo
          RuleInfo.new("sql_in_param", "SQL statement in request parameter",
            "Flags a query, form or JSON parameter whose value is a complete SQL statement the client wrote for the server to run.",
            Category::INFOLEAK)
        end

        # Necessary substrings of the keywords: `ele` of SELECT and DELETE (and of the SELECT a
        # WITH holds), `nsert`, `pdate`. A whole keyword would open on `in`, `se` or `de`, pairs
        # common enough in text that the vectorized scan walked most blocks of the bench's JSON
        # POST: 7.8µs for INSERT alone against 0.66µs for each of these.
        NEEDLES  = {"ele".to_slice, "nsert".to_slice, "pdate".to_slice}
        KEYWORDS = {"select".to_slice, "insert".to_slice, "update".to_slice, "delete".to_slice, "with".to_slice}

        # Byte tests on the header, not `MediaType.essence`: this runs on every request with a
        # body, and the essence is a fresh string each time.
        FORM_CT = "x-www-form-urlencoded".to_slice
        JSON_CT = "json".to_slice

        MAX_PARAMS =   64
        MAX_VALUE  = 4096
        MAX_DEPTH  =   32

        IDENT  = "(?:[a-z_][\\w$]{0,63}|\"[^\"\\n]{1,64}\"|`[^`\\n]{1,64}`|\\[[^\\]\\n]{1,64}\\])"
        QIDENT = "#{IDENT}(?:\\.#{IDENT}){0,2}"
        ITEM   = "(?:\\*|" + QIDENT + "(?:\\.\\*)?|[a-z_]\\w*\\s*\\([^()]{0,256}\\)|'[^'\\n]{0,256}'|\\d+(?:\\.\\d+)?)(?:\\s+as\\s+" + IDENT + ")?"
        ALIAS  = "(?:\\s+(?:as\\s+)?" + IDENT + ")??"
        WHERE  = "where\\s+" + QIDENT + "\\s*(?:=|<>|!=|<=|>=|<|>|in\\s*\\(|like\\s+')"
        CLAUSE = "(?:#{WHERE}|(?:(?:inner|cross|(?:left|right|full)(?:\\s+outer)?)\\s+)?join\\s+#{QIDENT}|(?:order|group)\\s+by\\s+#{QIDENT}|limit\\s+\\d)"

        private def self.rx(source : String) : Regex
          Utf8.tolerant(Regex.new("\\A\\s*" + source, Regex::Options::IGNORE_CASE))
        end

        # Each statement shape, with the capture groups `statement` reads. The SELECT and DELETE
        # shapes end in a capture that is set when a clause or `;` follows the table.
        class_getter select_stmt : Regex do
          rx("\\(?\\s*select\\s+(?:(?:distinct|all)\\s+)?(?:top\\s*\\(?\\d+\\)?\\s+)?" \
             "(#{ITEM}(?:\\s*,\\s*#{ITEM})*)\\s+from\\s+(#{QIDENT})#{ALIAS}\\s*(?:\\)?\\s*(;)?\\s*\\z|(#{CLAUSE}))")
        end
        class_getter delete_stmt : Regex do
          rx("delete\\s+from\\s+(#{QIDENT})#{ALIAS}\\s*(?:(;)?\\s*\\z|(#{WHERE}))")
        end
        class_getter insert_stmt : Regex do
          rx("insert\\s+(?:(?:ignore|or\\s+(?:replace|ignore))\\s+)?into\\s+#{QIDENT}\\s*" \
             "(?:\\(\\s*#{QIDENT}(?:\\s*,\\s*#{QIDENT})*\\s*\\)\\s*)?(?:values\\s*\\(|select\\s|set\\s+#{QIDENT}\\s*=|default\\s+values)")
        end
        class_getter update_stmt : Regex { rx("update\\s+#{QIDENT}#{ALIAS}\\s+set\\s+#{QIDENT}\\s*=") }
        class_getter with_stmt : Regex { rx("with\\s+(?:recursive\\s+)?#{IDENT}\\s+as\\s*\\(\\s*select\\s") }

        # A name no prose word is: qualified, underscored, quoted, bracketed or backticked.
        class_getter marked_name : Regex { /[._"`\[]/ }
        # A select list no sentence is: `*`, a list, a call, a quoted literal, or a marked name.
        # Not a bare number: "Select 2 from the menu" is prose.
        class_getter marked_list : Regex { /[*,(._"`\[']/ }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          target = ctx.req.target
          qi = target.byte_index('?')
          hit = qi.try { |i| in_form(target.byte_slice(i + 1), "query") if keyword?(target.to_slice[i + 1..]) }
          hit ||= in_body(ctx)
          return unless hit
          acc << Detection.new("sql_in_param", Category::INFOLEAK, ctx.host, ctx.url,
            "SQL statement in request parameter", Store::Severity::Medium,
            "#{hit[0]}: #{hit[1]}", ctx.fid)
        end

        private def keyword?(bytes : Bytes) : Bool
          NEEDLES.any? { |n| AsciiBytes.contains_ci?(bytes, n) }
        end

        # {evidence label, keyword} of the first parameter holding a statement. Only a form or
        # JSON body has parameters, and only its first BODY_CAP bytes are ever read. The raw
        # bytes answer the keyword question unless the body is content-encoded, where the
        # keyword only exists after decoding.
        private def in_body(ctx : Context) : {String, String}?
          body = ctx.detail.request_body
          return if body.nil? || body.empty?
          return unless ct = ctx.req.headers.get?("Content-Type")
          form = AsciiBytes.contains_ci?(ct.to_slice, FORM_CT)
          return unless form || AsciiBytes.contains_ci?(ct.to_slice, JSON_CT)
          return unless text = candidate_text(ctx, body, form)
          form ? in_form(text, "form") : in_json(text)
        end

        private def candidate_text(ctx : Context, body : Bytes, form : Bool) : String?
          unless Proxy::Codec::ContentDecode.content_encoded?(ctx.detail.request_head)
            raw = body[0, {body.size, Context::BODY_CAP}.min]
            return unless form ? keyword?(raw) : json_statement?(raw)
            return ctx.request_body_text
          end
          return unless text = ctx.request_body_text
          text if form ? keyword?(text.to_slice) : json_statement?(text.to_slice)
        end

        # Does a JSON string holding one of NEEDLES open with a keyword and a space, after
        # leading whitespace (raw or `\n`-escaped) and one `(`? Read from the bytes: the
        # `updated_at`, `deleted` and `selected` keys most API records carry pass the substring
        # scan, and the text getter plus a regex over every quote cost 70µs and 51 KB on the
        # bench's `JSON records POST`. Each hit walks back to its string's opening quote, never
        # past the previous hit, so the walk is linear in the body; MAX_PARAMS hits per needle
        # bound the calls, the same budget the form and JSON readers get.
        private def json_statement?(bytes : Bytes) : Bool
          NEEDLES.each do |needle|
            at = 0
            floor = 0
            MAX_PARAMS.times do
              break unless pos = AsciiBytes.index_ci(bytes, needle, at)
              at = pos + needle.size
              next unless spelled_keyword?(bytes, pos - 1)
              open = string_start(bytes, pos, floor)
              return true if open && statement_head?(bytes, open + 1)
              floor = pos + 1
            end
          end
          false
        end

        # A whole keyword followed by a space starts at `i`: what a hit on `ele` in `selected` or
        # `deleted` is not, decided before any walk back to the string's quote.
        private def spelled_keyword?(bytes : Bytes, i : Int32) : Bool
          i >= 0 && KEYWORDS.any? { |k| keyword_at?(bytes, i, k) }
        end

        # The opening quote of the JSON string around `pos`, searching back no further than
        # `floor` (where the previous hit's search began) or MAX_VALUE bytes.
        private def string_start(bytes : Bytes, pos : Int32, floor : Int32) : Int32?
          k = pos - 1
          stop = {floor, pos - MAX_VALUE}.max
          while k >= stop
            return k if bytes[k] == '"'.ord && (k == 0 || bytes[k - 1] != '\\'.ord)
            k -= 1
          end
          nil
        end

        private def statement_head?(bytes : Bytes, i : Int32) : Bool
          i = skip_json_space(bytes, i)
          i = skip_json_space(bytes, i + 1) if i < bytes.size && bytes[i] == '('.ord
          KEYWORDS.any? { |k| keyword_at?(bytes, i, k) }
        end

        private def skip_json_space(bytes : Bytes, i : Int32) : Int32
          while i < bytes.size
            if AsciiBytes.whitespace?(bytes[i])
              i += 1
            elsif escaped_space?(bytes, i)
              i += 2
            else
              break
            end
          end
          i
        end

        private def keyword_at?(bytes : Bytes, i : Int32, keyword : Bytes) : Bool
          e = i + keyword.size
          e < bytes.size && AsciiBytes.range_eq_ci?(bytes, i, e, keyword) &&
            (AsciiBytes.whitespace?(bytes[e]) || escaped_space?(bytes, e))
        end

        private def escaped_space?(bytes : Bytes, i : Int32) : Bool
          i + 1 < bytes.size && bytes[i] == '\\'.ord && (bytes[i + 1] == 'n'.ord || bytes[i + 1] == 'r'.ord || bytes[i + 1] == 't'.ord)
        end

        # `URI::Params` also splits on `;`, which ends a statement and would cut it off.
        private def in_form(encoded : String, where : String) : {String, String}?
          count = 0
          URI::Params.parse(encoded.gsub(';', "%3B")) do |name, value|
            break if (count += 1) > MAX_PARAMS
            if keyword = statement(value) || (value.includes?('%') ? statement(URI.decode_www_form(value)) : nil)
              return {"#{evidence_text(name)} (#{where})", keyword}
            end
          end
          nil
        end

        private def in_json(text : String) : {String, String}?
          strings = [] of {String, String}
          collect(RawJson.parse(text), "JSON", 0, strings)
          strings.each do |(name, value)|
            if keyword = statement(value)
              return {"#{evidence_text(name)} (JSON)", keyword}
            end
          end
          nil
        rescue JSON::ParseException
          nil
        end

        # Every string value with the key it sits under (an array element takes its array's).
        private def collect(node : JSON::Any, name : String, depth : Int32, found : Array({String, String})) : Nil
          return if depth > MAX_DEPTH || found.size >= MAX_PARAMS
          if s = node.as_s?
            found << {name, s}
          elsif h = node.as_h?
            h.each { |k, v| collect(v, k, depth + 1, found) }
          elsif a = node.as_a?
            a.each { |v| collect(v, name, depth + 1, found) }
          end
        end

        # The statement's leading keyword, uppercased; nil unless the value is a marked statement.
        private def statement(value : String) : String?
          v = value.bytesize > MAX_VALUE ? value.byte_slice(0, MAX_VALUE) : value
          if m = SqlInParam.select_stmt.match(v)
            "SELECT" if marked_select?(m)
          elsif m = SqlInParam.delete_stmt.match(v)
            "DELETE" if m[2]? || m[3]? || SqlInParam.marked_name.matches?(m[1])
          elsif SqlInParam.insert_stmt.matches?(v)
            "INSERT"
          elsif SqlInParam.update_stmt.matches?(v)
            "UPDATE"
          elsif SqlInParam.with_stmt.matches?(v)
            "WITH"
          end
        end

        private def marked_select?(m : Regex::MatchData) : Bool
          !!(m[3]? || m[4]? || SqlInParam.marked_name.matches?(m[2]) || SqlInParam.marked_list.matches?(m[1]))
        end
      end
    end
  end
end
