require "uri"
require "../../raw_json"
require "../../ascii_bytes"
require "./rule"
require "./sent"
require "./sql_statement"

module Gori
  module Probe
    module Passive
      # A request parameter whose value is a whole SQL statement (category "infoleak"). A client
      # that sends `SELECT … FROM …` is asking the server to run SQL it wrote, so anyone can edit
      # the statement. This is the design flaw itself, read from one request, not an injection
      # test, and the statement also hands every client the table and column names.
      #
      # A query parameter, an urlencoded form field, or a JSON string at any depth is read when
      # its value (percent-decoded once more if it still holds an escape) opens with SELECT,
      # INSERT, UPDATE, DELETE or WITH and a space. Two tiers then decide, listed in `TIERS`:
      #   * the parameter NAME says SQL: it contains `sql`, or is `statement` or `stmt`. The
      #     statement's structure is enough: keywords in order (`SELECT … FROM <table>`,
      #     `INSERT INTO <table> … VALUES (`, `UPDATE <table> SET col =`, `DELETE FROM <table>`,
      #     `WITH x AS (SELECT`), anything after the table. Medium.
      #   * any other name: the structure, plus a mark no English sentence carries (a `*`, a
      #     column list, a call, a literal, a qualified, quoted or underscored name, a subquery,
      #     or after the table a comparison, `IS NULL`, `IN (`, `BETWEEN`, `LIKE`, ORDER/GROUP BY,
      #     LIMIT, UNION SELECT or a final `;`); no sentence text after the statement (three
      #     ordinary words in a row, a blank line then a word, `slow?`); and a 2xx response that
      #     is not HTML. Low, and the evidence says "neutral name".
      # In both tiers a table that is an article or determiner (`the`, `my`, …) is a sentence.
      #
      # Refused look-alikes: "Select a plan from the list", `Select "United States" from the
      # dropdown`, "Delete from my account", a chat prompt or forum post that opens with a
      # statement and goes on in prose, a site search answered with an HTML results page, a
      # search for "update", a GraphQL document, a JSON filter DSL whose KEYS are `select`/`from`,
      # a SQL word in a parameter NAME, and a Base64 or hex blob. Evidence is the parameter name,
      # the tier and the leading keyword, never the statement.
      #
      # A documented query API under a neutral name (Salesforce `q=SELECT … FROM Account`, Cosmos
      # DB, Elasticsearch `_sql`) fires at Low. It is a by-design query interface to review and
      # dismiss, not an injection.
      #
      # Known misses: a neutral name answered with HTML, a neutral name whose statement is
      # followed by prose, a neutral-name `SELECT name FROM users` (the shape of "Select one
      # from below"), statement kinds outside the five keywords, a leading SQL comment, a keyword
      # escaped past its first letter (`%53%45LECT`, JSON `SELECT`), more than 64 values
      # that open with a keyword before the statement, and a form past its 1024th field.
      class SqlInParam < Rule
        def info : RuleInfo
          RuleInfo.new("sql_in_param", "SQL statement in request parameter",
            "Flags a query, form or JSON parameter whose value is a complete SQL statement the client wrote for the server to run.",
            Category::INFOLEAK)
        end

        # How each tier reads a statement, and what it reports.
        record Tier, structure_only : Bool, severity : Store::Severity, label : String

        TIERS = {
          sql_name: Tier.new(true, Store::Severity::Medium, ""),
          neutral:  Tier.new(false, Store::Severity::Low, "; neutral name"),
        }

        SQL_NAMES = Set{"statement", "stmt"}

        # Necessary substrings of the keywords: `ele` of SELECT and DELETE (and of the SELECT a
        # WITH holds), `nsert`, `pdate`. A whole keyword would open on `in`, `se` or `de`, pairs
        # common enough in text that the vectorized scan walked most blocks of the bench's JSON
        # POST: 7.8µs for INSERT alone against 0.66µs for each of these.
        NEEDLES  = {"ele".to_slice, "nsert".to_slice, "pdate".to_slice}
        KEYWORDS = {"select".to_slice, "insert".to_slice, "update".to_slice, "delete".to_slice, "with".to_slice}

        # Byte tests on the header, not `MediaType.essence`: this runs on every request with a
        # body, and the essence is a fresh string each time.
        FORM_CT      = "x-www-form-urlencoded".to_slice
        JSON_CT      = "json".to_slice
        TEXT_CT      = "text/plain".to_slice
        MULTIPART_CT = "multipart/form-data".to_slice

        # Values that open with a keyword, read per request; the budget an ordinary field never
        # spends. MAX_FIELDS bounds the form walk itself, MAX_GATE_HITS the JSON byte scan.
        MAX_CANDIDATES =   64
        MAX_FIELDS     = 1024
        MAX_GATE_HITS  = 1024
        MAX_VALUE      = 4096
        MAX_DEPTH      =   32

        record Hit, label : String, keyword : String, severity : Store::Severity

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless app = ctx.app
          budget = MAX_CANDIDATES
          each_candidate(app) do |name, value, where|
            break if (budget -= 1) < 0
            next unless hit = judge(ctx, name, value, where)
            # A trace has the statements that ran, `db.statement`, and an address like `/analytics/query` takes them.
            next if CredentialToThirdParty.outsider?(ctx.host) || (hit.severity.low? && Sent.report?(app, named: false) && !asked?(app, name))
            acc << Detection.new("sql_in_param", Category::INFOLEAK, ctx.host, ctx.url,
              "SQL statement in request parameter", hit.severity, "#{hit.label}: #{hit.keyword}", ctx.fid)
            break
          end
        end

        # `{"query":"SELECT …"}` is a question, and a line of a log says when it was or how grave.
        private def asked?(app : Context, name : String) : Bool
          name == "query" && app.inputs.any?(&.path.==(name)) && app.inputs.none? { |input| SqlInParam.logged.matches?(input.path) }
        end

        class_getter logged : Regex { Utf8.tolerant(/(?:\A|\.)(?:level|severity|events?|type|message|msg|duration\w{0,8}|time\w{0,8}|ts|elapsed\w{0,8})(?:\z|[.\[])/i) }

        private def keyword?(bytes : Bytes) : Bool
          NEEDLES.any? { |n| AsciiBytes.contains_ci?(bytes, n) }
        end

        # Every {name, value, where} whose value opens with a keyword: the query first, then a
        # form or JSON body. No other body has parameters, and only the first BODY_CAP bytes of one
        # that is not multipart are ever read. The raw bytes answer the keyword question unless the body is
        # content-encoded, where the keyword only exists after decoding.
        private def each_candidate(ctx : Context, & : String, String, String ->) : Nil
          target = ctx.req.target
          if (qi = target.byte_index('?')) && keyword?(target.to_slice[qi + 1..])
            form_candidates(target.byte_slice(qi + 1)) { |name, value| yield name, value, "query" }
          end
          body = ctx.detail.request_body
          return if body.nil? || body.empty? || !(ct = ctx.req.headers.get?("Content-Type"))
          body_candidates(ctx, body, ct) { |name, value, where| yield name, value, where }
        end

        private def body_candidates(ctx : Context, body : Bytes, ct : String, & : String, String, String ->) : Nil
          if MULTIPART_CT.size <= ct.bytesize && AsciiBytes.contains_ci?(ct.to_slice, MULTIPART_CT)
            return ctx.multipart_fields.each { |(name, value)| yield name, value, "form" if opens_statement?(value) }
          end
          form = AsciiBytes.contains_ci?(ct.to_slice, FORM_CT)
          # `fetch` sends a string as `text/plain`.
          return unless form || AsciiBytes.contains_ci?(ct.to_slice, JSON_CT) || (body[0] === '{' && AsciiBytes.contains_ci?(ct.to_slice, TEXT_CT))
          return unless text = candidate_text(ctx, body, form)
          if form
            form_candidates(text) { |name, value| yield name, value, "form" }
          else
            json_candidates(text) { |name, value| yield name, value, "JSON" }
          end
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

        # `URI::Params` also splits on `;`, which ends a statement and would cut it off.
        private def form_candidates(encoded : String, & : String, String ->) : Nil
          fields = 0
          URI::Params.parse(encoded.gsub(';', "%3B")) do |name, value|
            break if (fields += 1) > MAX_FIELDS
            value = URI.decode_www_form(value) if !opens_statement?(value) && value.includes?('%')
            yield name, value if opens_statement?(value)
          end
        end

        private def json_candidates(text : String, & : String, String ->) : Nil
          strings = [] of {String, String}
          begin
            collect(RawJson.parse(text), "JSON", 0, strings)
          rescue JSON::ParseException
            return
          end
          strings.each { |(name, value)| yield name, value }
        end

        # Every string that opens with a keyword, with the key it sits under (an array element
        # takes its array's).
        private def collect(node : JSON::Any, name : String, depth : Int32, found : Array({String, String})) : Nil
          return if depth > MAX_DEPTH || found.size >= MAX_CANDIDATES
          if s = node.as_s?
            found << {name, s} if opens_statement?(s)
          elsif h = node.as_h?
            h.each { |k, v| collect(v, k, depth + 1, found) }
          elsif a = node.as_a?
            a.each { |v| collect(v, name, depth + 1, found) }
          end
        end

        private def judge(ctx : Context, name : String, value : String, where : String) : Hit?
          v = value.bytesize > MAX_VALUE ? value.byte_slice(0, MAX_VALUE) : value
          return unless (statement = SqlStatement.parse(v)) && !statement.determiner
          tier = sql_name?(name) ? TIERS[:sql_name] : TIERS[:neutral]
          unless tier.structure_only
            return unless statement.marked && !statement.prose && answered_as_data?(ctx)
          end
          Hit.new("#{evidence_text(name)} (#{where}#{tier.label})", statement.keyword, tier.severity)
        end

        private def sql_name?(name : String) : Bool
          down = name.downcase
          down.includes?("sql") || SQL_NAMES.includes?(down)
        end

        # A results page is not evidence that the server ran what it was sent.
        private def answered_as_data?(ctx : Context) : Bool
          return false unless resp = ctx.response
          (200..299).includes?(resp.status) && !ctx.html?
        end

        # The value opens, after whitespace and one `(`, with a keyword and a space.
        private def opens_statement?(value : String) : Bool
          bytes = value.to_slice
          i = skip_space(bytes, 0)
          i = skip_space(bytes, i + 1) if i < bytes.size && bytes[i] == '('.ord
          KEYWORDS.any? { |k| keyword_at?(bytes, i, k) }
        end

        private def skip_space(bytes : Bytes, i : Int32) : Int32
          while i < bytes.size && AsciiBytes.whitespace?(bytes[i])
            i += 1
          end
          i
        end

        # Does a JSON string holding one of NEEDLES open with a keyword and a space, after
        # leading whitespace (raw or `\n`-escaped) and one `(`? Read from the bytes: the
        # `updated_at`, `deleted` and `selected` keys most API records carry pass the substring
        # scan, and the text getter plus a regex over every quote cost 70µs and 51 KB on the
        # bench's `JSON records POST`. Each hit walks back to its string's opening quote, never
        # past the previous hit, so the walk is linear in the body. MAX_GATE_HITS bounds the
        # calls for a body made of nothing but the fragment.
        private def json_statement?(bytes : Bytes) : Bool
          NEEDLES.each do |needle|
            at = 0
            floor = 0
            MAX_GATE_HITS.times do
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
      end
    end
  end
end
