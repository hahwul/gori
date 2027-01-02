require "uri"
require "./types"
require "./evidence"
require "./differential"
require "./insertion_points"
require "../../utf8"
require "../../ascii_bytes"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active error-based SQL injection probe. When a query parameter is concatenated into a SQL
      # statement, a value that BREAKS the SQL string/number literal makes the database refuse to
      # parse the statement, and a verbose backend echoes the parser's own diagnostic ("You have an
      # error in your SQL syntax…", `ORA-00933`, "Unclosed quotation mark after the character
      # string…") straight into the response. That leaked, database-specific error message is the
      # tell this rule confirms.
      #
      # It sends a baseline (the ORIGINAL request, unchanged) plus one probe per param whose value is
      # the param's ORIGINAL value with a syntax-breaking suffix appended (URL-encoded `'"`), every
      # other param left alone. A param is flagged ONLY when a specific DB-error signature appears in
      # the PROBE body and is ABSENT from the baseline body.
      #
      # Three FP guards stack — the first two in the shape the SSTI rule uses to prove EVALUATION
      # rather than reflection:
      #   * the DIFFERENTIAL — the signature must be present after the break and absent before it.
      #     An endpoint that is PERMANENTLY broken (always renders a DB error, e.g. a misconfigured
      #     page) carries the signature in the baseline too, so the difference is empty and nothing
      #     fires. Only a NEW error induced by our syntax break counts.
      #   * a SPECIFIC signature we NEVER send ourselves — the payload is only `'"`, never any of the
      #     signature strings, so a matched signature is the database talking, not our input echoed
      #     back. (Ordinary reflection of the `'"` payload — with no DB error — matches nothing.)
      #   * the REPEAT — a parameter that showed one is asked again with the quotes the other way
      #     round, after a second baseline, and must show one again. A database error that comes and
      #     goes (a lock, a lost connection) lands on one probe, not on both and neither baseline.
      # A production server hides that message behind a plain 500. So a parameter whose probe crashed the
      # handler without one is asked for the PARITY of its quotes: an odd number
      # must fail as that probe did while an even one does not. A parser that reads a doubled quote as one
      # character of a string counts them like that. A shell-like splitter does so too, but fails on a
      # double quote as well, which means nothing between single ones. A value that holds quotes itself
      # may be in a filter language of the API's own, and is not asked.
      #
      # The signature set is deliberately narrow (curated DB diagnostics, no bare "error"/"sql"/
      # "syntax"), matched case-insensitively against the DECODED, scrubbed, capped body text so an
      # invalid-UTF-8 byte can never make the PCRE `ORA-\d{5}` scan raise.
      #
      # This COMPLEMENTS `backslash_powered`, which is structural and error-message-FREE (it reads a
      # `\` vs `\\` asymmetry and never needs the backend to leak a string). This rule instead
      # catches the endpoints that DO leak a verbose DB error — including NUMERIC contexts (`id=42`
      # → `id=42'"`), where the backslash-escaping asymmetry does not appear because a lone `\` in a
      # numeric literal is not an escape. The two together cover both the quiet (structural) and the
      # loud (error-leaking) faces of the same injection surface. Insertion points come from the
      # shared `InsertionPoints` model (query today).
      #
      # The same `'"` breaks an XPath string literal, so the SAME responses are also read for an
      # XPath library's own diagnostic (XPATH_SIGNATURES) under a second code,
      # `xpath_injection_error`, with the identical proof: present in the probe, absent from both
      # baselines, never sent by us. No request is added, and one rule toggle covers both, which
      # is why this is not a sibling rule: a sibling would send the same probe twice. A probe
      # leaking a SQL signature reports SQL injection only.
      class ErrorBasedSqli < Rule
        # Probe at most this many params per flow (in enumeration order, across all locations).
        # Bounds the request count so a wide param set stays light-touch; AGGRESSIVE raises the cap.
        MAX_PROBE_PARAMS            =  6
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Appended (URL-encoded, wire-ready) to a param's ORIGINAL value. Decodes server-side to a
        # single quote followed by a double quote — one of the two breaks whichever string literal
        # the value sits in, and the unmatched quote errors most numeric contexts too. We only ever
        # send this; we never send any signature string, so a matched signature proves a real DB error.
        PAYLOAD = "%27%22" # → '"
        # The same break for the repeat, under a URL no cache has seen.
        PAYLOAD_AGAIN = "%22%27" # → "'

        # Quotes in the order they are asked for, and whether the handler has to fail. Not by turns, as
        # a pool with one broken backend would. The last four are for a server that fails now and then.
        PARITY = [{"%27%27", false}, {"%27", true}, {"%27%27%27", true}, {"%22", false}] +
                 [{"%27" * 4, false}, {"%27" * 5, true}, {"%27" * 6, false}, {"%27" * 7, true}]

        # A quote in a value as it stands in the request.
        QUOTED = Utf8.tolerant(/["']|%2[27]|\\u002[27]/i)

        # Curated, DB-specific parser diagnostics, matched case-insensitively as substrings against
        # the decoded body. Kept narrow ON PURPOSE — no bare "error"/"sql"/"syntax", which would
        # false-match ordinary prose. Oracle's numbered `ORA-\d{5}` is handled by regex below.
        #
        # These say that the STATEMENT did not parse, so each is proof by itself.
        SYNTAX_SIGNATURES = [
          # MySQL / MariaDB
          "you have an error in your sql syntax",
          # PostgreSQL
          "unterminated quoted string at or near",
          "unterminated quoted identifier at or near",
          "syntax error at or near",
          # MS SQL Server
          "unclosed quotation mark after the character string",
          "incorrect syntax near",
          # Oracle (ORA-##### handled by ORA_SIGNATURE below)
          "quoted string not properly terminated",
          "sql command not properly ended",
          # SQLite
          "unrecognized token:",
          # H2, DB2, MS Access, ClickHouse
          "org.h2.jdbc.jdbcsqlsyntaxerrorexception",
          "syntax error in sql statement",
          "syntax error in string in query expression",
          "db::exception: syntax error",
          # Spring's own words around any database's parser error
          "bad sql grammar [",
          # Hibernate's HQL parser
          "org.hibernate.query.syntaxexception",
          "org.hibernate.hql.internal.ast.querysyntaxexception",
          "org.hibernate.queryexception: expecting ",
          "org.hibernate.queryexception: unexpected char",
          # Doctrine's DQL parser
          "[syntax error] line 0, col",
          # node-postgres and what wraps it, sent as JSON without the message
          "scanner_yyerror",
          # node drivers for MySQL, CockroachDB, Snowflake, BigQuery, Firebird
          "er_parse_error",
          "\": syntax error",
          "sql compilation error: syntax error",
          "sql compilation error:\nsyntax error line",
          "sql compilation error:\\nsyntax error line",
          "sql compilation error:\nparse error line",
          "sql compilation error:\\nparse error line",
          "syntax error: unclosed string literal",
          "dynamic sql error",
          "syntax error (missing operator) in query expression",
        ]

        # Driver and wrapper names, printed with ANY database error. The quote can also have been
        # refused as a VALUE by a bound parameter (`invalid input syntax for type integer: "42'"`),
        # and a connection can fail on its own, so these count only on a page without DATA_ERROR.
        DRIVER_SIGNATURES = [
          "warning: mysql",
          "mysqli_",
          "mysql_fetch",
          "valid mysql result",
          "mysqlexception",
          "pg_query()",
          "pg_exec()",
          "postgresql query failed",
          "psqlexception",
          "microsoft ole db provider for sql server",
          "system.data.sqlclient.sqlexception",
          "sqlite3::",
          "sqlite3.operationalerror",
          "sqlite_error",
          "db2 sql error: sqlcode",
          # PHP on the `false` a refused query returns, which is all that is left of the error when
          # nobody asks for it
          "to a member function fetch",
          "to a member function num_rows",
          "property \"num_rows\" on bool",
          "mysql_num_rows()",
          # Generic drivers — kept specific: bare "jdbc" was dropped (it matches any page
          # documenting a JDBC connection string or a Java stack trace, and the differential
          # cannot suppress it when the surrounding content varies between baseline and probe).
          "sqlstate[",
          "odbc sql",
        ]
        SIGNATURES = SYNTAX_SIGNATURES + DRIVER_SIGNATURES

        # What a database says about a value it could not convert or store, or a connection it could
        # not make: SQLSTATE classes 08, 22 and 23 and the same errors in each server's own words. Nor
        # is a lock that somebody else held (class 40), a column that does not exist (a sort key in
        # quotes of its own), or a full-text query that does not parse. The statement itself parsed.
        DATA_ERROR = Utf8.tolerant(Regex.new([
          "SQLSTATE(?:\\[|[:=\\s]{1,2})(?:08|22|23|40)[0-9A-Z]{3}",
          "\\[(?:1040|1044|1045|1049|1203|2002|2003|2005|2006|2013)\\]|\\(HY000/(?:1040|1203|2002|2003|2006)\\)",
          "General error: (?:1264|1265|1292|1366|1406|1525|2006|1267|314[0-3]|3685|3692)\\b",
          "Invalid JSON (?:path expression|text)|invalid input (?:syntax|value) for |value too long for type |out of range for type ",
          "Conversion failed when converting|Error converting data type|would be truncated",
          "Incorrect (?:integer|decimal|double|string|date|datetime|time|timestamp) value",
          "Truncated incorrect|Data too long for column|SQLITE_MISMATCH|datatype mismatch",
          "Too many connections|too many clients|server has gone away|connection (?:refused|timed out)",
          "database is locked|Deadlock found|deadlock detected|Lock wait timeout",
          "no such column|Unknown column|Invalid column name|\\b(?:42S22|42703)\\b|column .{1,80} does not exist",
          "\\bfts5: |malformed MATCH|syntax error in tsquery|syntax error, unexpected",
        ].join('|'), Regex::Options::IGNORE_CASE))

        # XPath engines' own diagnostics: exception classes and API names that appear in a stack
        # trace or a PHP warning, never prose. `javax.xml.xpath` (JAXP), `System.Xml.XPath` and
        # its internal parser namespace (.NET), PHP's DOMXPath and SimpleXML warnings, libxml2's
        # error line, lxml's and Nokogiri's exception classes, and the W3C syntax error code Saxon
        # and other XPath 2.0+ engines print. Lower-case, matched like SIGNATURES.
        #
        # Checked against installed libraries: JAXP, Nokogiri, and libxml2 2.9.13 and 2.13.9, which
        # print `XPath error : Invalid predicate` / `Invalid expression`; the space before the colon
        # is what keeps prose ("XPath error: …") out. Not checked against an installed library:
        # the PHP, .NET and lxml entries and XPST0003.
        XPATH_SIGNATURES = [
          "javax.xml.xpath.xpathexpressionexception",
          "system.xml.xpath.xpathexception",
          "ms.internal.xml.xpath",
          "domxpath::",
          "simplexmlelement::xpath()",
          "xpath error : invalid",
          "xpathevalerror",
          "nokogiri::xml::xpath::syntaxerror",
          "xpst0003",
        ]

        # Oracle's numbered diagnostic (e.g. ORA-00933). WORD-BOUNDED so it cannot match inside a
        # larger token — without the `\b`, `aurora-12345` contains `ora-12345` and false-fires.
        # Run ONLY on the decoded+scrubbed String, so the regex can never see an invalid-UTF-8 byte.
        # Not the numbers about a value or a connection: an invalid number (01722), a date that does
        # not parse (018xx), a value too large (12899), a PL/SQL value error with the line it names
        # (06502, 06512), no row (01403), no session or a bad login (00018, 00020, 01017), a deadlock
        # (00060), a column that does not exist (00904), and the listener's 12xxx.
        ORA_SIGNATURE = /\bORA-(?!00060|00904|01722|018\d\d|12\d{3}|065[01]2|01403|00018|00020|01017)\d{5}\b/i

        # Whether a page holds any of the signatures above, in one pass: looking for each in turn
        # walks a page of 256 KiB some forty times.
        ANY_SIGNATURE = Utf8.tolerant(Regex.new((SIGNATURES + XPATH_SIGNATURES).map { |sig| Regex.escape(sig) }.join('|') + "|\\bORA-\\d{5}\\b",
          Regex::Options::IGNORE_CASE))

        # The longest signature, and the characters around it that its `\b` looks at.
        LONGEST = (SIGNATURES + XPATH_SIGNATURES).max_of(&.bytesize) + 4

        def info : RuleInfo
          RuleInfo.new("sqli_error_based", "Error-based SQL and XPath injection",
            "Appends a quote-breaking payload to each query, form or JSON parameter and each id in the path; flags one where a " \
            "database or XPath error signature appears in the probe response but not in the clean baseline.",
            Category::ACTIVE)
        end

        # The captured request and a probe for each value; on a signature the captured request
        # once more and the probe that showed it, for one in the path an unknown id too, on a crash without
        # one the PARITY. Static annotation for the Rules sub-tab + the manual-run estimate (the analyzer
        # sends the exact count for the flow at hand; AGGRESSIVE can send more).
        def requests_per_flow : Range(Int32, Int32)
          segments = InsertionPoints::MAX_SEGMENTS
          2..(2 + (2 + PARITY.size) * (MAX_PROBE_PARAMS + segments) + segments)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE, path: true) || return nil
          InsertionPoints.dedup_key("sqli_error_based", detail, s.method, s.path, slots)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE, path: true) || return nil
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          # One probe per param: that param's value = original + PAYLOAD, all others verbatim.
          first = ErrorBasedSqli.quotes(detail, slots)
          again = slots.map { |slot| InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: PAYLOAD_AGAIN)}]) }
          params = slots.map { |slot| Param.new(slot.place, slot.name, slot.raw_value) }
          key = InsertionPoints.dedup_key("sqli_error_based", detail, s.method, s.path, slots)
          parity = slots.flat_map do |slot|
            PARITY.map { |(quotes, _)| InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: quotes)}]) }
          end
          unknown = slots.select { |slot| slot.segment && s.method == "GET" }.map do |slot|
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(replace: ErrorBasedSqli.unknown(slot.raw_value))}])
          end
          Plan.new(baseline, params, key, first + [baseline] + again + parity + unknown, shared: 1 + first.size)
        end

        # An id of the same kind as `id` that no record is likely to have. Its page is what the path gets
        # whatever is wrong with it, and on a site about databases that may quote an error message. Of a GET
        # alone, since a record may have it all the same.
        def self.unknown(id : String) : String
          case
          when id.each_char.all?(&.ascii_number?)
            id.size < 10 ? "1987654321" : id[0...-3] + id[-3..].tr("0123456789", "9876543210")
          when Sitemap.template_class(id) == "{date}" then "1903-02-01"
          when Route.fold(id) != id                   then id[0...-4] + id[-4..].tr("0123456789abcdefABCDEF", "fedcba9876543210543210")
          else                                             Miner::Canary.fresh
          end
        end

        # The first probe of each parameter, which other rules ask as well to see whether its value is
        # looked up: whichever comes first, `Answers` has it for the rest.
        def self.quotes(detail : Store::FlowDetail, slots : Array(InsertionPoints::Slot)) : Array(Bytes)
          slots.map { |slot| InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: PAYLOAD)}]) }
        end

        # results = [baseline, probe per param, baseline, second probe per param, PARITY per param, an unknown
        # id per segment of the path]. What follows the first probes is for a parameter that leaked something
        # or crashed the handler.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          params = plan.params.size
          case results.size
          when 1          then !Evidence.complete?(results[0])
          when 1 + params then (0...params).none? { |i| signature?(results, 1 + i) || silent?(plan, results, i) }
          else                 false
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          params = plan.params.size
          at = results.size - 1 - params
          return false if at < 0
          return (0...params).none? { |i| signature?(results, 1 + i) } if at == 0
          return leak(plan, results, at).nil? if at <= params
          param, asked = (at - 1 - params).divmod(PARITY.size)
          return !leaks?(plan, results, segments(plan)[at - 1 - params - params * PARITY.size]) if param >= params
          !silent?(plan, results, param) || signature?(results, 1 + param) || !(0...asked).all? { |k| parity?(plan, results, param, k) }
        end

        # Whether both probes of a parameter leaked an error of one kind.
        private def leaks?(plan : Plan, results : Array(Repeater::Result), param : Int32) : Bool
          first = leak(plan, results, 1 + param)
          !first.nil? && leak(plan, results, 2 + plan.params.size + param).try(&.xpath) == first.xpath
        end

        # Whether an unknown id in place of this one leaks the same. Another error is the application's about a
        # record that is not there (`ORA-01403: no data found`).
        private def anyway?(plan : Plan, results : Array(Repeater::Result), param : Int32) : Bool
          at = segments(plan).index(param) || return false
          other = leak(plan, results, 2 + (2 + PARITY.size) * plan.params.size + at) || return false
          other.signature == leak(plan, results, 1 + param).try(&.signature)
        end

        # The parameters that are segments of the path.
        private def segments(plan : Plan) : Array(Int32)
          plan.params.each_index.select { |i| plan.params[i].location == InsertionPoints::PATH }.to_a
        end

        # Whether a parameter's first probe failed the handler, which did not fail on the captured request,
        # and the PARITY can tell why. One that catches its errors may answer them with 400, as it does a
        # value that is no number. A gateway that gave up or a limiter says nothing about the value.
        private def silent?(plan : Plan, results : Array(Repeater::Result), param : Int32) : Bool
          return false unless (answer = results[1 + param]?) && Evidence.complete?(answer)
          base, status = probe_status(results[0]), probe_status(answer)
          return false if base >= 500 || base == status
          value = plan.params[param].canary
          return false unless status.in?(400, 422) ? !BooleanBlindSqli::NUMERIC_VALUE.matches?(value.scrub) : status >= 500 && !status.in?(503, 504)
          !QUOTED.matches?(value)
        end

        # Whether leg `k` of a parameter's PARITY answered as a string literal does: like the first probe
        # where the query breaks, and in any way but that where it does not, since `ann''` is a name that
        # few have. A login that let the captured request in counts each of those, and may lock the account.
        private def parity?(plan : Plan, results : Array(Repeater::Result), param : Int32, k : Int32) : Bool
          leg = 2 + 2 * plan.params.size + param * PARITY.size + k
          answer = results[leg]?
          return false unless answer && Evidence.complete?(answer)
          status, failed = probe_status(answer), probe_status(results[1 + param])
          return status == probe_status(results[0]) if !PARITY[k][1] && BooleanBlindSqli.login?(fields(plan))
          PARITY[k][1] ? status == failed : status != failed && status < 500 && !status.in?(408, 429)
        end

        # Fire a param when both of its probes leaked an error of one kind that NEITHER baseline
        # shows. One grouped Detection per kind, listing the affected params + the signature each
        # leaked.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          params = plan.params.size
          found = (0...params).select { |i| leaks?(plan, results, i) && !anyway?(plan, results, i) }
            .compact_map { |i| leak(plan, results, 1 + i).try { |leak| {i, leak} } }
          sql, xpath = found.partition { |(_, leak)| !leak.xpath }
          silent = (0...params).select do |i|
            silent?(plan, results, i) && PARITY.each_index.all? { |k| parity?(plan, results, i, k) }
          end
          [
            finding(sql, plan, detail, "sqli_error_based", "Error-based SQL injection (database error induced)"),
            quote_finding(silent, plan, detail),
            finding(xpath, plan, detail, "xpath_injection_error", "Error-based XPath injection (XPath engine error induced)"),
          ].compact
        rescue
          [] of Detection
        end

        private def quote_finding(params : Array(Int32), plan : Plan, detail : Store::FlowDetail) : Detection?
          first = params.first? || return nil
          names = params.join(", ") { |i| named(plan.params[i]) }
          Detection.new("sqli_error_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "SQL injection (one or three single quotes break the query, two do not)", Store::Severity::High,
            "#{names}: 1, 3 and 5 single quotes fail, 2, 4 and a double one do not"[0, 120], detail.row.id,
            leg: 2 + 2 * plan.params.size + first * PARITY.size + 1)
        end

        private def finding(found : Array({Int32, Leak}), plan : Plan, detail : Store::FlowDetail,
                            code : String, title : String) : Detection?
          return nil if found.empty?
          evidence = found.join(", ") { |(i, leak)| "#{named(plan.params[i])}: #{leak.signature.inspect}" }
          Detection.new(code, Category::ACTIVE, detail.row.host, detail.row.url, title,
            Store::Severity::High, evidence[0, 120], detail.row.id, leg: 1 + found.first[0])
        end

        # Single-response fallback (module facade / a one-shot caller): the differential needs two
        # baselines + two probes, so one response alone yields nothing.
        # The analyzer always calls detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        record Leak, signature : String, xpath : Bool

        # Does answer `leg` hold a signature where it is not the captured page?
        private def signature?(results : Array(Repeater::Result), leg : Int32) : Bool
          probe = results[leg]?
          return false unless probe && Evidence.complete?(probe)
          ANY_SIGNATURE.matches?(Utf8.text(Differential.changed(decoded_text(probe).to_slice, decoded_text(results[0]).to_slice, LONGEST)))
        end

        # The error answer `leg` shows and neither baseline does.
        private def leak(plan : Plan, results : Array(Repeater::Result), leg : Int32) : Leak?
          return nil unless signature?(results, leg)
          base_body = baseline_text(plan, results) || return nil
          base_low = base_body.downcase
          probe_body = decoded_text(results[leg])
          if sig = new_db_error(probe_body, base_body, base_low)
            Leak.new(sig, xpath: false)
          elsif sig = new_signature(XPATH_SIGNATURES, probe_body.downcase, base_low)
            Leak.new(sig, xpath: true)
          end
        end

        # The combined baseline body text (`base1\nbase2`), or nil to DECLINE the whole flow.
        # Both baselines must have come back COMPLETE: a truncated baseline (ok? but cut short by an
        # early close or the capture ceiling) may end BEFORE a DB-error signature that is in fact
        # always present on this endpoint, so `base_low` would lack it and every probe carrying that
        # same permanent error would read as an INDUCED one. The differential only means something
        # against a baseline gori read in full. The combined text also means a signature present in
        # EITHER baseline suppresses the finding.
        private def baseline_text(plan : Plan, results : Array(Repeater::Result)) : String?
          first, second = results[0]?, results[1 + plan.params.size]?
          return nil unless first && second && Evidence.complete?(first) && Evidence.complete?(second)
          "#{decoded_text(first)}\n#{decoded_text(second)}"
        end

        # The first DB-error signature present in `probe_body` but ABSENT from the baseline
        # (`base_low` is the pre-lowercased baseline). Returns a short, SAFE label for evidence — a
        # DB error string is not a secret — capped so it can't bloat the row. nil when the probe
        # leaks no new signature.
        private def new_db_error(probe_body : String, base_body : String, base_low : String) : String?
          probe_low = probe_body.downcase
          if sig = new_signature(SYNTAX_SIGNATURES, probe_low, base_low)
            return sig
          end
          refused = DATA_ERROR.matches?(probe_body) && !DATA_ERROR.matches?(base_body)
          if !refused && (sig = new_signature(DRIVER_SIGNATURES, probe_low, base_low))
            return sig
          end
          if m = ORA_SIGNATURE.match(probe_body)
            ora = m[0]
            return ora[0, 40] unless ORA_SIGNATURE.matches?(base_body)
          end
          nil
        end

        # The first of `signatures` in the probe and in neither baseline, capped for evidence.
        private def new_signature(signatures : Array(String), probe_low : String, base_low : String) : String?
          signatures.each do |sig|
            return sig[0, 40] if AsciiBytes.index(probe_low.to_slice, sig.to_slice) && !AsciiBytes.index(base_low.to_slice, sig.to_slice)
          end
          nil
        end
      end
    end
  end
end
