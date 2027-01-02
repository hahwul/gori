require "./rule"
require "./markup"
require "./secrets"
require "./named_secret"
require "./cleartext_credentials"
require "./secret_in_url"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # Response-body disclosures (category "infoleak", except mixed-content under "headers"):
      # private IPs, server error/stack traces, leaked credentials, and active mixed content.
      # Response-gated; scans the shared, decoded `ctx.body_text`.
      class BodyLeaks < Rule
        def info : RuleInfo
          RuleInfo.new("body_leaks", "Response body leaks",
            "Scans response bodies for private IPs, stack traces, secrets, mixed content, and insecure form actions.",
            Category::INFOLEAK)
        end

        # RFC 1918 private-IP ranges with valid 0-255 octets, required to stand alone (not
        # embedded in a longer dotted/word token). The leading/trailing guards keep multi-segment
        # version strings such as "10.1.2.3.4" or "v10.1.2.3" out of the match. Loopback
        # (127.0.0.1) is DELIBERATELY excluded: it is not an internal-network address, aids no
        # reconnaissance (everyone knows localhost), and is ubiquitous in JS bundles, source maps,
        # dev configs, and CSP report URIs — flagging it was almost pure false positive.
        #
        # A letter of an escape may stand in front of one (`http:\u002F\u002F10.0.0.1`), and the full stop of a
        # sentence behind it, or the domain that gives an address a name (`10.0.0.5.nip.io`).
        class_getter private_ip : Regex { Utf8.tolerant(/(?:(?<![\w.])|(?<=\\u002[Ff7]|\\u0022|%2[Ff]|\\[nrt]))(?:10(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}|172\.(?:1[6-9]|2\d|3[01])(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){2}|192\.168(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){2})(?!\w|\.(?!(?:nip|sslip)\.io\b)\w)/) }

        # Server-side error / stack-trace signatures, each tightened to a specific frame or
        # exception shape so a mere SYMBOL MENTION in documentation / tutorials / package
        # registries (e.g. "config/routes.rb:15", "ActiveRecord::Base", "org.springframework
        # .boot", "System.ArgumentException") does NOT match — only an actual backtrace frame
        # or a `Type: message` / newline-`at` disclosure does. {pattern, evidence label}.
        #
        # The three line-anchored frames use `^` under `/m`, NOT the `(?:\n|\A)` spelling they
        # were written with. The two mean the same thing — `^` under PCRE2_MULTILINE matches at
        # the subject start and just after every `\n`, which is exactly where `\A` or a consumed
        # `\n` leaves the cursor — but the alternation DEFEATS PCRE2's start optimization: with
        # it the engine has no usable first-code-unit set and walks every offset, while `^` lets
        # it memchr from newline to newline. Measured over a 64 KiB minified bundle (which has
        # almost no newlines, i.e. the case the optimization should win biggest on): Node.js
        # frame 239.9µs → 30.4µs, Spring trace 183.6µs → 24.5µs. Same shape as this file's
        # per-pattern-literal note below: give PCRE something to skip on.
        #
        # Crystal's `m` sets PCRE2_DOTALL as well as PCRE2_MULTILINE, so it also makes `.` match
        # a newline. Harmless for exactly these three: none of them contains a bare `.` — every
        # dot is either escaped (`\.`) or inside a character class — and a negated class such as
        # `[^)]*` has always crossed newlines regardless of the flag. Check that before adding
        # `/m` to a fourth.
        # Where each signature shows up, as data on the entry: `OnError` is a trace or exception that
        # an error handler renders, so a 2xx page carrying one is quoting it (an issue tracker, a
        # forum, docs); `Inline` is a runtime diagnostic printed into whatever page was being built
        # (PHP's display_errors, a driver's SQLSTATE), so it counts on any status. Below 400 the
        # passive check reports an `OnError` entry as Low, since an API that answers its errors
        # with a 200 leaks the same trace; `verbose_error` does not read it there at all.
        # `ErrorOnly` is a trace in a spelling documentation shares (HTML-escaped quotes), which
        # neither reads on a page that is not an error. `Message` is a sentence that scripts hold too (a
        # list of errors to leave out of a report), so the passive check reads it outside of them only.
        enum Shown
          Inline
          OnError
          ErrorOnly
          Message
        end

        # The last field is a prefilter for a pattern PCRE cannot skip a clean body on, because it
        # opens on whitespace or on a word every page holds (`at `): a piece of the pattern's own
        # source that every match must contain. `spec/probe/passive/prefilter_spec.cr` checks that.
        # `TextSieve` reads what else a match must contain off the source itself.
        # One that opens on a single character and looks back from there costs half of an alternation.
        # A `'` as JSON and HTML may have it too.
        private QUOTE = %q((?:\\?'|\\u0027|&#(?:0?39|x27);))

        class_getter error_signatures : Array({Regex, String, Shown, Regex?, TextSieve::Needs}) do
          ([
            # A real CPython traceback is ALWAYS the header followed by its first `File "…",
            # line N` frame, so the frame is required here — the header ALONE is prose (a
            # tutorial, a changelog, a Q&A page NAMING the traceback), which is the same "not
            # when merely named" screen every neighbour below already carries. The gap is
            # bounded and `[\s\S]` rather than `.` under `/m`, both to keep the header and its
            # frame adjacent (prose plus an unrelated example frame 200 chars later must not
            # join) and to leave the DOTALL caveat above about `/m` untouched. `\\?"` admits the
            # JSON-escaped form (`File \\"/app/x.py\\", line 42`), the shape an API error
            # response embeds a traceback in — the `[^"]*` path already spans the backslashes
            # of a Windows path either way.
            {/Traceback \(most recent call last\):[\s\S]{0,40}?File \\?"[^"]*", line \d+/, "Python traceback", Shown::OnError},
            # A real CPython frame (`File "x.py", line N`) — the exact shape, so a bare
            # "app.py:42" path reference (the old colon form's false positive) stays out.
            {/File \\?"[^"\r\n]*\.py\\?", line \d+/, "Python stack frame", Shown::OnError, /\.py\\?", line \d/},
            # The same frame through an HTML escaper, as aiohttp's and CherryPy's error pages print it.
            {/File &(?:quot|#34);[^&]*&(?:quot|#34);, line \d+/, "Python stack frame", Shown::ErrorOnly},
            # Ruby backtrace frame: the `:in ` distinguishes a real frame from a config path.
            {/\.rb:\d+:in /, "Ruby backtrace frame", Shown::OnError},
            # Tomcat's own error page leaves the `at` out, and a module or a class loader stands in
            # front of a `/`.
            {/(?:\bat |^\t)[\w.$\/@\-]+\([\w$]+(?:\.java:|\.kt:|\.scala:|\.groovy:|\.clj:)\d+\)/m, "Java stack frame", Shown::OnError, /:(?<=\.java:|\.kt:|\.scala:|\.groovy:|\.clj:)\d+\)/},
            # The same frame inside a JSON string, as Spring Boot's `trace` member prints it: the
            # escaped tab puts a `t` right before `at`, so the `\b` above never holds there.
            {/\\tat [\w.$\/@\-]+\([\w$]+(?:\.java:|\.kt:|\.scala:|\.groovy:|\.clj:)\d+\)/, "Java stack frame", Shown::OnError},
            # One of the objects Jackson writes a `Throwable` as.
            {/"fileName"\s*:\s*"[\w$]+\.(?:java|kt|scala|groovy)"\s*,\s*"lineNumber"\s*:\s*-?\d/, "Java stack frame", Shown::OnError},
            # Two in a row with no `at`: a list of them in JSON (Play), or what `Arrays.toString` made of one.
            {/\([\w$]{1,100}(?:\.java:|\.kt:|\.scala:|\.groovy:|\.clj:)\d{1,6}\)(?:\\?"\s{0,40},\s{0,40}\\?"|, )[\w.$\/@\-<>]{3,300}\((?:[\w$]{1,100}\.(?:java|kt|scala|groovy|clj):\d|Native Method|Unknown Source)/, "Java stack frame", Shown::OnError, /:(?<=\.java:|\.kt:|\.scala:|\.groovy:|\.clj:)\d+\)/},
            {/^\s+at [\w.$<>]+ \([^)]*:\d+:\d+\)/m, "Node.js stack frame", Shown::OnError, /at [\w.$<>]+ \(/},
            # An awaited call, a constructor and a frame with no function in it, which a trace may hold alone.
            {/^ {0,4}    at (?:(?:async |new )[^()\r\n]{1,200} \(|(?:async )?(?=(?:file:\/\/)?(?:[A-Z]:)?[\/\\]))[^()\r\n]{1,300}:\d+:\d+\)?\r?$/m, "Node.js stack frame", Shown::OnError, /^ {0,4}    at /m},
            # The same frame inside JSON: one string with escaped newlines (Express and Nest error
            # bodies) or one string per frame (Apollo's `extensions.stacktrace`).
            {/(?:\\n|") {0,6}  at (?:async )?(?:[\w.$<>\[\] ]{1,200} \()?[^\s"()]{1,300}:\d+:\d+\)?(?=\\n|")/, "Node.js stack frame", Shown::OnError, %r{  at }},
            # Express's default handler (finalhandler) escapes the stack onto ONE line, each
            # newline a `<br>` and each indent `&nbsp;`, which the line-anchored frame above
            # cannot see. The markup plus a `path:line:col` is that page and nothing else.
            {/<br> &nbsp; &nbsp;at \S[^<]*?:\d+:\d+/, "Node.js stack frame", Shown::OnError},
            # In a JSON string the letter of an escaped newline may stand right before the word, here and
            # in the next one, where `\b` never holds.
            # The colon stands before its message. A parts list has `ORA-10250` on its own, and an error
            # answer the code alone (`"code":"ORA-00942"`).
            {/ORA-(?<=\bORA-|\\nORA-)\d{5}(?:<\/\w{1,9}>)?:/, "Oracle error", Shown::Inline},
            {/ORA-(?<=\bORA-|\\nORA-)\d{5}\b/, "Oracle error", Shown::ErrorOnly},
            # PDO's bracket, and the suffix Go's pgx puts on every PostgreSQL error.
            {/SQLSTATE(?<=\bSQLSTATE|\\nSQLSTATE)(?:\[| [0-9A-Z]{5}\))/, "SQL error", Shown::Inline},
            # What the drivers of the other databases say, in the server's own words: MySQL and
            # MariaDB, PostgreSQL, SQL Server, SQLite (Node and Python), MongoDB, and the member
            # node's mysql2 adds to an error that was sent whole. .NET's JSON writers escape quotes.
            {/You have an error in your SQL syntax; check the manual/, "MySQL error", Shown::Inline},
            {/(?:syntax error|unterminated quoted (?:string|identifier)) at or near (?:\\?"|&(?:quot|#34);|\\u0022)/, "PostgreSQL error", Shown::Inline, %r{ at or near }},
            {/Unclosed quotation mark after the character string|Incorrect syntax near (?:the keyword )?(?:'|&#0?39;|\\u0027)/, "SQL Server error", Shown::Inline},
            {/\bSQLITE_ERROR: (?=[a-z0-9]+ (?:\\?["']|&(?:quot|#\d\d);|\\u0022|\w))|\bsqlite3\.OperationalError: /, "SQLite error", Shown::Inline},
            {/\bE11000 duplicate key error collection/, "MongoDB error", Shown::Inline},
            {/"sqlMessage"\s*:\s*"/, "MySQL error", Shown::Inline},
            {/\bMysql2::Error: /, "MySQL error", Shown::OnError},
            {/\bUnknown column (?<!Mysql2::Error: Unknown column )(?:\\?'|\\u0027|&#0?39;)[^'\\&]{1,80}(?:\\?'|\\u0027|&#0?39;) in (?:\\?'|\\u0027|&#0?39;)(?:where|field|order|group|on|having) /, "MySQL error", Shown::OnError},
            {/\bAccess denied for user (?<!Mysql2::Error: Access denied for user )(?:\\?'|\\u0027|&#0?39;)[^'\\&]{0,80}(?:\\?'|\\u0027|&#0?39;)@/, "MySQL error", Shown::OnError},
            {/\bInvalid (?:column|object) name (?:'|&#0?39;|\\u0027)/, "SQL Server error", Shown::OnError},
            # node-postgres sends its error as an object of the server's own fields. SQLAlchemy ends
            # every error with a link, and Prisma names the call, with the file under it.
            {/"severity"\s*:\s*"(?:ERROR|FATAL)"\s*,\s*"code"\s*:\s*"[0-9A-Z]{5}"/, "PostgreSQL error", Shown::OnError},
            {/sqlalche\.me\\?\/e\\?\/\d\d\\?\//, "SQLAlchemy error", Shown::OnError},
            {/Invalid `(?:[\w$]{1,80}\.){1,6}[\w$]{1,80}\(\)` invocation/, "Prisma error", Shown::OnError},
            # The driver's own class in front of what the server said: Ruby's pg (and mysql2, above),
            # Python's psycopg through SQLAlchemy, and classic ASP's OLE DB.
            {/\bPG::[A-Z]\w{0,60}: ERROR:|\(psycopg2?\.(?:errors\.)?\w{1,60}\) /, "PostgreSQL error", Shown::OnError},
            {/Microsoft OLE DB Provider for [\s\S]{1,90}?error '/, "OLE DB error", Shown::OnError},
            {/Microsoft (?:VBScript (?:runtime|compilation)|JET Database Engine)[\s\S]{1,90}?error '80/, "Classic ASP error", Shown::OnError},
            # A Java/.NET exception only counts as a disclosure when error-shaped: followed by a
            # `: message` or a newline-`at` frame — not when merely named in prose.
            {/\bjava\.lang\.(?:[A-Z]\w+)?(?:Error|Exception)(?::|\r?\n\s*at )/, "Java exception", Shown::OnError},
            # The same for any other package (`org.postgresql.util.PSQLException: ERROR: …`), and the
            # member Spring Boot 1 names the class in. Documentation prints both, so only an error
            # response counts. The depth is bounded for the reason the .NET one is.
            {/\b(?!java\.lang\.)(?:javax?|jakarta|org|com|net|io)(?:\.[a-z_]\w{0,40}){1,8}\.(?:[A-Z]\w{0,60}\$)?[A-Z]\w{0,80}(?:Exception|Error)(?::|\r?\n\s*at )/, "Java exception", Shown::ErrorOnly,
             /(?:Exception|Error)(?::|\r?\n\s*at )/},
            {/"exception"\s*:\s*"(?:[a-z_]\w{0,40}\.){1,8}[A-Z][\w$]{0,80}(?:Exception|Error)"/, "Java exception", Shown::ErrorOnly},
            # Require a real stack-frame shape (start-of-line `at …(` call site) like the sibling
            # Java/Node frames — a bare "…at org.springframework.Foo…" in prose must NOT match.
            {/^\s*at org\.springframework\.[\w.$]{4,}\(/m, "Spring framework trace", Shown::OnError, /springframework/},
            # Any namespace depth under System or Microsoft (`System.Collections.Generic.
            # KeyNotFoundException`, `Microsoft.AspNetCore.Http.BadHttpRequestException`), with the
            # same error-shaped tail, so a type merely named in prose still does not match. The
            # depth is bounded: an open repeat was quadratic on a body of `System.` segments.
            {/\b(?:System|Microsoft)(?:\.[A-Z]\w*){0,8}\.[A-Z]\w*Exception(?: \(0x[0-9A-Fa-f]{8}\))?(?::|\r?\n\s*at )/, ".NET exception", Shown::OnError,
             /Exception(?: \(0x[0-9A-Fa-f]{8}\))?(?::|\r?\n\s*at )/},
            # ASP.NET Web API's error body: the type and the trace are members, so neither has the
            # tail above, and without a .pdb no frame has a position.
            {/"[Ee]xceptionType"\s*:\s*"[\w.`+]+"\s*,\s*"[Ss]tackTrace"\s*:\s*"[^"]/, ".NET exception", Shown::OnError},
            # A .NET frame with its source position, the shape a developer exception page prints.
            {/\bat [\w.`<>$]+\([^)\r\n]*\) in [^\r\n]*\.(?:cs|vb|fs|cshtml|razor):line \d+/, ".NET stack frame", Shown::OnError, /\.(?:cs|vb|fs|cshtml|razor):line \d+/},
            # Without a .pdb no frame has a position: the trace in a member of its own, or two in a row, whose
            # arguments have no `:` as those of Java and Node do.
            {/"\w{0,20}[Ss]tack_?[Tt]race(?<=[Ss]tack[Tt]race|[Ss]tack_[Tt]race)\w{0,10}"\s*:\s*"(?:\\[rn]| )*+at [\w.`+<>\[\],]{3,200}\((?!\w{1,80}\.(?:java|kt|scala|groovy):|Native Method|Unknown Source)/, ".NET stack frame", Shown::OnError, /race(?<=[Ss]tack[Tt]race|[Ss]tack_[Tt]race)/},
            {/^[ \t]+at [\w.`<>+]{3,200}\((?!Native Method|Unknown Source)[^():\r\n]*\)\r?\n[ \t]+at [\w.`<>+]{3,200}\([^():\r\n]*\)/m, ".NET stack frame", Shown::OnError, /\)\r?\n[ \t]+at /},
            # Rails: any ActiveRecord class, but only when error-shaped (`: message` / newline-
            # `at`), so a real error (RecordNotFound, Rollback, StatementInvalid, …) is caught
            # while the ubiquitous doc mention "ActiveRecord::Base guide" is not. The class may be
            # nested (`ActiveRecord::Encryption::Errors::Decryption`).
            {/\bActiveRecord(?:::[A-Z]\w+){1,6}(?::(?!:)|\r?\n\s*at )/, "Rails error", Shown::OnError},
            {/\b(?:NoMethodError|NameError|NoMatchingPatternError)(?::| \()/, "Ruby error", Shown::OnError},
            # Laravel with APP_DEBUG answering a JSON request: the exception class, its file and
            # its line as adjacent members, never one of them alone.
            {/"exception"\s*:\s*"[\w\\]+"\s*,\s*"file"\s*:\s*"[^"]+\.php"\s*,\s*"line"\s*:\s*\d+/, "Laravel exception (APP_DEBUG)", Shown::OnError},
            # The file and the line alone, adjacent: Symfony, Slim, Whoops and any handler that
            # sends `getFile()` and `getLine()`.
            {/"file"\s*:\s*"[^"]+\.php"\s*,\s*"line"\s*:\s*\d+/, "PHP exception", Shown::OnError},
            # PHP puts two spaces there, and whatever wraps its log may leave one. Then it has to name the file, or it
            # may be the words of an article.
            {/PHP (?:Fatal error|Parse error|Warning|Notice): (?:[ ]|[^\n<]{1,400}?[\/\\][\w.\-]{1,80}\.(?:php|inc|module|install|phtml)(?::\d| on line \d))/, "PHP error", Shown::Inline},
            {/PHP (?:Fatal error|Parse error|Warning|Notice):/, "PHP error", Shown::ErrorOnly},
            # The same errors as rendered TO A BROWSER, which the `PHP ` prefix above never sees.
            # That prefix is the LOG spelling (error_log, or display_errors with html_errors=Off);
            # a page served by the web SAPI with display_errors on emits
            # `<b>Warning</b>:  mysqli_connect(): … in <b>/var/www/db.php</b> on line <b>12</b>`
            # — the string "PHP " appears nowhere in it. So the single most common PHP disclosure
            # there is, the one that actually reaches a client, was the one shape no signature here
            # matched. Anchored on the emitted `<path>.php … on line <N>` tail rather than on the
            # severity word: `.php` is the literal PCRE skips on, where an alternation of
            # Warning/Notice/Fatal would anchor on prose. The optional `</b>`/`<b>` admit both
            # html_errors settings from one pattern. Precision tier is the `\.php\(\d+\)` frame
            # below: a page QUOTING the error matches too, exactly as it does there.
            # A template's file has another name (`.phtml`, `.inc`), so the markup stands for it there,
            # and CodeIgniter 3 prints a box of its own.
            {/\.php(?:<\/[bi]>)? on line (?:<[bi]>)?\d+/, "PHP error output", Shown::Inline},
            {/<\/b> on line <b>\d+<\/b>|<h4>A PHP Error was encountered<\/h4>/, "PHP error output", Shown::Inline},
            # A real PHP stack/trace frame ("… /var/www/app.php(42): …") — the paren+line form
            # a path reference lacks; keeps the FP-prone bare "app.php:42" colon form out. The call, or
            # `eval()'d code`, comes after a colon, which prose about `foo.php(12)` has not.
            {/\.php\(\d+\)(?= ?:)/, "PHP stack frame", Shown::Inline},
            # A Go panic dump: the `goroutine N [state]:` header is the runtime's exact shape,
            # so a prose mention of "goroutine" does not match. No `\b`, for the escaped newline again.
            {/goroutine \d+ \[[\w ,]+\]:/, "Go stack trace", Shown::OnError},
            # One by its first frame (PHP's `#0`, .NET's `at`, Lua's `[C]:`, a file and its line), since on a
            # page that is no error the words alone head a field of every bug report.
            {/^Stack trace:\s*(?:\n|#\d)/m, "stack trace", Shown::ErrorOnly},
            {/^Stack trace:(?:\s*+(?:#\d|at [\w.$<>`+\[\],]{1,200}\(|[\w$]{1,80}(?:[.\/][\w$<>]{1,80})++\(|\[C\]:|\S{1,200}:\d+: in )|[ \t\r]*+\n[\s\S]{0,300}?(?:\.(?:[cm]?[jt]sx?|java|kt|scala|rb|go|exs?|cr|php|rs|swift|dart|cs|py|lua|cpp)[:(]\d|\bline \d|goroutine \d))/m, "stack trace", Shown::Inline},
            # The seam .NET prints between a trace and that of the exception inside it.
            {/--- End of (?:inner exception )?stack trace/, ".NET stack frame", Shown::OnError},
            # Drupal's own message, which gives the file and the line in markup of its own.
            {/\(line <em class="placeholder">\d+<\/em> of <em class="placeholder">/, "PHP error output", Shown::Inline},
            # What a database says to a value of the wrong type, which is the first answer an id that is
            # no id gets, and to a query on a table that is not there. The plain words among them count
            # on an error answer only.
            {/\bCast to \w{1,20} failed for value /, "MongoDB error", Shown::OnError},
            {/"ok"\s*:\s*0(?:\.0)?\s*,\s*(?:"errmsg"\s*:\s*"(?:[^"\\]++|\\.){0,200}+"\s*,\s*)?"code"\s*:\s*\d{1,7}\s*,\s*"codeName"\s*:\s*"/, "MongoDB error", Shown::OnError, /"codeName"/},
            {/\bMongoServerError: /, "MongoDB error", Shown::OnError},
            {/\binvalid input (?:syntax for (?:type )?[a-z]|value for enum )/, "PostgreSQL error", Shown::ErrorOnly},
            {/\bpq: [a-z]/, "PostgreSQL error", Shown::ErrorOnly},
            {/\b(?:relation|column) (?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);)[^"\\&]{1,120}(?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);) does not exist(?! (?!at (?:character|[a-z]+\.))[a-z])/, "PostgreSQL error", Shown::ErrorOnly, %r{ does not exist}},
            {/\bTable (?<!\d Table )(?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);)[\w$\-]{1,64}\.[\w$\-]{1,64}(?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);) doesn(?:\\?'|\\u002[27]|&(?:quot|#0?3[49]);)t exist/, "MySQL error", Shown::OnError, /t exist/},
            {/\bno such (?:table|column): \w/, "SQLite error", Shown::ErrorOnly, /such (?:table|column): /},
            {/\bunrecognized token: (?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);)/, "SQLite error", Shown::ErrorOnly},
            {/near (?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);).{1,80}?(?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);): syntax error/, "SQLite error", Shown::ErrorOnly, /: syntax error/},
            {/\bConversion failed when converting /, "SQL Server error", Shown::ErrorOnly},
            {/\bThe multi-part identifier /, "SQL Server error", Shown::ErrorOnly},
            # "Incorrect syntax near" and "Unclosed quotation mark" of a server in Korean, Japanese, Chinese,
            # Spanish, French and German.
            {/근처의 구문이 잘못되었습니다|뒤에 닫히지 않은 인용 부호가 있습니다|付近に不適切な構文があります|附近有语法错误|后的引号不完整|Sintaxis incorrecta cerca de |Syntaxe incorrecte vers |Falsche Syntax in der N(?:ä|&auml;)he von /, "SQL Server error", Shown::ErrorOnly},
            # Told by an ordinary statement with a value too much, too long or of another type.
            {/\boperator does not exist: /, "PostgreSQL error", Shown::ErrorOnly},
            {/\bcolumn \w{1,63}\.\w{1,63} does not exist/, "PostgreSQL error", Shown::ErrorOnly, %r{ does not exist}},
            {/\bfunction [\w.]{1,64}\([\w ,.\[\]"\\]{0,200}\) does not exist/, "PostgreSQL error", Shown::ErrorOnly, /\) does not exist/},
            {/\bsyntax error at end of input\b/, "PostgreSQL error", Shown::ErrorOnly},
            {/\bvalue too long for type character/, "PostgreSQL error", Shown::ErrorOnly},
            {/\bis out of range for type (?:integer|bigint|smallint)/, "PostgreSQL error", Shown::ErrorOnly, %r{ out of range for type }},
            {/\binvalid byte sequence for encoding /, "PostgreSQL error", Shown::ErrorOnly},
            {/\bmust appear in the GROUP BY clause/, "PostgreSQL error", Shown::ErrorOnly},
            {/\bpermission denied for (?:table|relation|schema|view) \w/, "PostgreSQL error", Shown::ErrorOnly},
            {/\bProcedure or function (?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);)?[\w.$\[\]]{1,128}(?:\\?["']|\\u002[27]|&(?:quot|#0?3[49]);)? expects parameter /, "SQL Server error", Shown::ErrorOnly, %r{ expects parameter }},
            {/\bCould not find stored procedure /, "SQL Server error", Shown::ErrorOnly},
            {/\bError converting data type \w+ to \w+/, "SQL Server error", Shown::ErrorOnly},
            {/\bCannot insert the value NULL into column /, "SQL Server error", Shown::ErrorOnly},
            {/\bCannot insert duplicate key row in object /, "SQL Server error", Shown::ErrorOnly},
            {/\bString or binary data would be truncated/, "SQL Server error", Shown::ErrorOnly},
            {/\bMust declare the scalar variable /, "SQL Server error", Shown::ErrorOnly},
            {/\]\[SQL Server\]|\[Microsoft\]\[ODBC /, "SQL Server error", Shown::OnError},
            {/\b(?:Data too long|Data truncated|Out of range value) for column /, "MySQL error", Shown::ErrorOnly},
            {/\bIncorrect (?:integer|datetime|date|decimal|double|string) value: /, "MySQL error", Shown::ErrorOnly},
            {/\bField #{QUOTE}[\w$\-]{1,64}#{QUOTE} doesn(?:\\?'|\\u0027|&#0?39;)t have a default value/, "MySQL error", Shown::ErrorOnly, /t have a default value/},
            {/\bColumn #{QUOTE}[\w.$\-]{1,128}#{QUOTE} in (?:where|field|order|group|on) (?:clause|list|statement) is ambiguous/, "MySQL error", Shown::ErrorOnly, %r{ is ambiguous}},
            {/\bXPATH syntax error: /, "MySQL error", Shown::ErrorOnly},
            {/\bThe used SELECT statements have a different number of columns/, "MySQL error", Shown::ErrorOnly},
            {/\bDB::Exception: /, "ClickHouse error", Shown::OnError},
            # The same through a library: Spring's JDBC template and Hibernate, Rust's sqlx, WordPress.
            {/\bbad SQL grammar \[/, "SQL error", Shown::OnError},
            {/\bJDBC exception executing SQL \[/, "SQL error", Shown::OnError},
            {/\berror returned from database: /, "SQL error", Shown::OnError, %r{ from database: }},
            {/<p class="wpdberror">/, "WordPress database error", Shown::Inline, /wpdberror/},
            # What a constraint says when it is broken, which is what an API sends back for a second sign-up
            # or a row that is still referred to: the table and the key by name.
            {/[ ]violates (?:unique|foreign key|not-null|check|exclusion) constraint/, "PostgreSQL error", Shown::OnError},
            {/\bDuplicate entry #{QUOTE}.{0,200}?#{QUOTE} for key /, "MySQL error", Shown::OnError},
            {/a foreign key constraint fails \(/, "MySQL error", Shown::OnError},
            {/\bViolation of (?:UNIQUE|PRIMARY) KEY constraint /, "SQL Server error", Shown::OnError},
            {/[ ]conflicted with the [A-Z ]{5,40} constraint /, "SQL Server error", Shown::OnError},
            {/\b(?:UNIQUE|NOT NULL|FOREIGN KEY|CHECK) constraint failed/, "SQLite error", Shown::OnError, %r{ constraint failed}},
            # The message of a runtime's own exception, sent on without its class or its trace
            # (`err.message`, `str(e)`): it names a member of the code. Only in an error answer and never in a
            # script, since scripts and documentation are full of them.
            {/\bCannot invoke (?:\\?"|\\u0022|&(?:quot|#34);)[\w.$<>()]{1,200}(?:\\?"|\\u0022|&(?:quot|#34);) because /, "Java exception message", Shown::Message},
            {/Cannot read propert(?:y|ies) (?:\S{1,80} )?of (?:undefined|null)/, "JavaScript exception message", Shown::Message},
            {/NoneType#{QUOTE} object /, "Python exception message", Shown::Message},
            {/\bCall to (?:a member function |undefined (?:method|function) )[\w\\:]{1,120}\(\)/, "PHP exception message", Shown::Message},
            {/\bundefined method .{1,80}? for (?:nil|an instance of|#<)/, "Ruby exception message", Shown::Message},
            {/\bruntime error: (?:invalid memory address|index out of range|slice bounds out of|integer divide by)/, "Go exception message", Shown::Message},
            {/\bObject reference not set to an instance of an object/, ".NET exception message", Shown::Message},
            # What a decoder says of a value that does not fit, naming the type it was to go into.
            {/\bcannot unmarshal \S{1,40}(?: \S{1,40})? into Go /, "Go exception message", Shown::Message},
            {/Error:Field validation for /, "Go exception message", Shown::Message},
            {/\bCannot deserialize value of type `/, "Java exception message", Shown::Message},
            {/\bFailed to convert (?:property )?value of type #{QUOTE}[\w.$\[\];]+#{QUOTE} to required type /, "Java exception message", Shown::Message, %r{ to required type }},
            {/\bValidation failed for argument \[\d+\] in /, "Java exception message", Shown::Message},
            {/\(class [\w.$]+(?:\[[^\]]{0,200}\])?\), not marked as ignorable/, "Java exception message", Shown::Message},
            {/\bNo enum constant [\w$]+\.[\w.$]/, "Java exception message", Shown::Message},
            {/\bCannot (?:set propert(?:y|ies) (?:\S{1,80} )?of (?:undefined|null)|destructure property )/, "JavaScript exception message", Shown::Message},
            {/\binvalid literal for int\(\) with base \d+: /, "Python exception message", Shown::Message},
            {/#{QUOTE} object has no attribute #{QUOTE}/, "Python exception message", Shown::Message},
            {/\b(?:Undefined (?:array key|variable|index|property)|Attempt to read property) (?:\\?"|\\u0022|&(?:quot|#34);|\$)/, "PHP exception message", Shown::Message},
            # A call to another host that failed, which names the host, and a file that is not there.
            {/\b(?:getaddrinfo (?:ENOTFOUND|EAI_AGAIN)|connect E(?:CONNREFUSED|HOSTUNREACH|TIMEDOUT)) [\w.:\-]+/, "JavaScript exception message", Shown::Message},
            {/\bENOENT: no such file or directory, \w+ #{QUOTE}/, "JavaScript exception message", Shown::Message},
            {/ConnectionPool\(host=#{QUOTE}/, "Python exception message", Shown::Message},
            {/\[Errno \d+\] No such file or directory: /, "Python exception message", Shown::Message},
            {/\bI\/O error on (?:GET|POST|PUT|DELETE|PATCH) request for /, "Java exception message", Shown::Message},
            {/\bdial tcp(?:: lookup)? [\w.:\-\[\]]+/, "Go exception message", Shown::Message},
            # More of them: a parser, a driver without a row, a call to a service that refused, a method that
            # got other arguments than it takes.
            {/\bstrconv\.(?:Atoi|Parse[A-Z][a-z]+): parsing /, "Go exception message", Shown::Message, /: parsing /},
            {/\bsql: (?:no rows in result set|Scan error on column index \d|database is closed|converting argument )/, "Go exception message", Shown::Message},
            {/\bmongo: no documents in result|\bthe provided hex string is not a valid ObjectID/, "Go exception message", Shown::Message},
            {/\bopen [^\s"]{1,200}: (?:no such file or directory|permission denied)/, "Go exception message", Shown::Message, /: (?:no such file or directory|permission denied)/},
            {/\brpc error: code = \w+ desc = /, "Go exception message", Shown::Message},
            {/\b(?:Get|Post|Put|Delete) (?:\\?"|\\u0022|&(?:quot|#34);)https?:\\?\/\\?\/[^"\\\s&]{1,300}(?:\\?["&]|\\u0022): /, "Go exception message", Shown::Message, /(?:Get|Post|Put|Delete) (?:\\?"|\\u0022|&(?:quot|#34);)https?:/},
            {/\bFor input string: (?:\\?"|\\u0022|&(?:quot|#34);)/, "Java exception message", Shown::Message},
            {/\bRequired request body is missing: /, "Java exception message", Shown::Message},
            {/\bclass [\w.$]+ cannot be cast to class [\w.$]+/, "Java exception message", Shown::Message, %r{ cannot be cast to class }},
            {/\bIndex -?\d+ out of bounds for length \d/, "Java exception message", Shown::Message, %r{ out of bounds for length }},
            {/\bfailed to lazily initialize a collection/, "Java exception message", Shown::Message},
            {/\bduring \[[A-Z]+\] to \[https?:/, "Java exception message", Shown::Message},
            {/\bcould not (?:prepare|execute|extract) (?:statement|query|ResultSet)\b/, "SQL error", Shown::Message},
            {/(?<![\w.$])[\w$]{1,80}(?:\.[\w$]{1,80}){1,6} is not a function\b/, "JavaScript exception message", Shown::Message, %r{ is not a function}},
            {/\bmust be a (?:24 character hex string|string of 12 bytes)/, "JavaScript exception message", Shown::Message},
            {/\bundefined local variable or method /, "Ruby exception message", Shown::Message},
            {/\bno implicit conversion (?:of \w+ )?(?:into|from) |\bwrong number of arguments \(given \d/, "Ruby exception message", Shown::Message},
            {/\b\w{1,80}\(\) (?:missing \d+ required (?:positional|keyword-only)|got an unexpected keyword|takes \d+ positional) argument/, "Python exception message", Shown::Message, /\(\) (?:missing \d+ required (?:positional|keyword-only)|got an unexpected keyword|takes \d+ positional) argument/},
            {/\bunsupported operand type\(s\) for /, "Python exception message", Shown::Message},
            {/\b(?:list|string|tuple) index out of range\b/, "Python exception message", Shown::Message},
            {/\bField #{QUOTE}\w+#{QUOTE} expected a number but got /, "Python exception message", Shown::Message, %r{ expected a number but got }},
            {/\bNullable object must have a value|\bSequence contains (?:no|more than one) (?:matching )?elements?\b/, ".NET exception message", Shown::Message},
            {/\bLogin failed for user #{QUOTE}|\bA network-related or instance-specific error occurred/, "SQL Server error", Shown::Message},
            {/\bNo type was found that matches the controller named /, ".NET exception message", Shown::Message},
            {/\barn:aws[\w\-]*:(?:sts|iam)::\d{12}:[^\s"]{1,300} is not authorized to perform: /, "AWS error", Shown::Message, %r{ is not authorized to perform: }},
            {/"root_cause"\s*:\s*\[\s*\{\s*"type"\s*:\s*"\w+_exception"/, "Elasticsearch error", Shown::Message},
            {/\b[\w\\]{1,120}\(\): Argument #\d+ \(\$\w+\) must be /, "PHP exception message", Shown::Message, /\(\): Argument #/},
            # The runtimes and libraries that print an error in words of their own: a panic, a frame with its
            # arity, `die` with its file, a template that did not render, a driver's class with its message.
            {/\bthread '[^'\r\n]{1,80}' (?:\(\d{1,10}\) )?panicked at /, "Rust panic", Shown::OnError, /panicked at /},
            {/(?:\.ex:|\.exs:)\d+: (?:anonymous fn\/\d|[A-Z][\w.]{1,200}\.[a-z_][\w?!]*\/\d)/, "Elixir stack frame", Shown::OnError, /(?:\.ex:|\.exs:)\d+: /},
            {/ at [^\s<>"']{1,300}\.(?:pl|pm|cgi) line \d+[.,]/, "Perl error", Shown::ErrorOnly, /\.(?:pl|pm|cgi) line \d/},
            {/The error occurred in (?:<b>)?[^<>\r\n]{1,300}\.cf[mc]: line \d/, "ColdFusion error", Shown::OnError},
            {/\.lua:\d+: (?:attempt to |bad argument #)/, "Lua error", Shown::OnError},
            {/\b(?:django\.db\.utils|psycopg\.errors|psycopg2\.errors|pymysql\.err|sqlalchemy\.exc|asyncpg\.exceptions|jinja2\.exceptions|requests\.exceptions|botocore\.exceptions|redis\.exceptions|cx_Oracle|oracledb\.exceptions)\.[A-Z]\w{2,60}: /, "Python exception", Shown::OnError},
            {/\bTwig[\\]{1,2}Error[\\]{1,2}[A-Z]\w{1,30}Error(?::| with message | in \\?["\'])/, "Twig error", Shown::OnError},
            {/FreeMarker template error(?: \(|:)/, "FreeMarker error", Shown::OnError},
            {/\bSQLCODE[:=] ?-\d{1,5}, SQLSTATE[:=]/, "DB2 error", Shown::OnError},
            {/\bQueryFailedError: |"driverError"\s*:\s*\{\s*"(?:length"\s*:\s*\d|errno"|errorNum"|sqlState"|code"\s*:\s*"(?:ER_|SQLITE_|\d))|"name"\s*:\s*"(?:QueryFailed|Sequelize(?:Database|UniqueConstraint|ForeignKeyConstraint))Error"/, "SQL error", Shown::OnError},
            # CGI::Carp's `fatalsToBrowser`.
            {/<h1>Software error:<\/h1>/, "Perl error", Shown::OnError},
          ] of {Regex, String, Shown} | {Regex, String, Shown, Regex}).map do |entry|
            {Utf8.tolerant(entry[0]), entry[1], entry[2], Utf8.tolerant(entry[3]?), TextSieve.needs(entry[0])}
          end
        end

        # After `http://` in the cleartext patterns below: a loopback host is not one. A browser
        # treats it as trustworthy and does not block it, nothing crosses a network, and it is a
        # development server's leftover (`http://localhost:35729/livereload.js`).
        PUBLIC_HOST = %q((?!(?:localhost|127\.\d{1,3}\.\d{1,3}\.\d{1,3}|\[::1\])(?:[:\/?#"'\s>]|\z)))

        # An active sub-resource (script/iframe) loaded over plain http on an https page —
        # genuine active mixed content (browsers block it; it signals an insecure dependency).
        # The (?<![-\w]) guard requires a real attribute boundary before `src`, so a hyphenated
        # data attribute (`data-src="http://…"`, a lazy-loading placeholder) doesn't false-match
        # — `\b` alone treated the hyphen as a boundary.
        class_getter mixed_active : Regex { Utf8.tolerant(/<(?:script|iframe|embed)\b[^>]*(?<![-\w])src\s*=\s*["']?http:\/\/#{PUBLIC_HOST}/i) }
        # A stylesheet or <object> is also ACTIVE mixed content (browsers block it). Attribute
        # order varies, so two lookaheads assert both attrs are present in the same <link> tag.
        # `[^<>]` for the reason `upgrade_meta` has: 250 KB of unclosed `<link` took 10 s.
        class_getter mixed_active_link : Regex { Utf8.tolerant(/<link\b(?=[^<>]*(?<![-\w])rel\s*=\s*["']?stylesheet)(?=[^<>]*(?<![-\w])href\s*=\s*["']?http:\/\/#{PUBLIC_HOST})[^<>]*>/i) }
        class_getter mixed_active_object : Regex { Utf8.tolerant(/<object\b[^>]*(?<![-\w])data\s*=\s*["']?http:\/\/#{PUBLIC_HOST}/i) }
        # PASSIVE mixed content: an http:// image/media on an HTTPS page. Lower impact (not
        # blocked, but tamperable + downgrades the lock icon).
        class_getter mixed_passive : Regex { Utf8.tolerant(/<(?:img|audio|video|source)\b[^>]*(?<![-\w])src\s*=\s*["']?http:\/\/#{PUBLIC_HOST}/i) }

        # A form on an HTTPS page that SUBMITS to a plain-http action: everything the user types
        # (credentials included) is sent in cleartext. Browsers flag this for password fields;
        # it's a distinct, higher-impact case than a passively-loaded sub-resource.
        class_getter insecure_form : Regex { Utf8.tolerant(/<form\b[^>]*(?<![-\w])action\s*=\s*["']?http:\/\/#{PUBLIC_HOST}/i) }

        # A button may send the form elsewhere than the form says.
        class_getter insecure_formaction : Regex { Utf8.tolerant(/<(?:button|input)\b(?:[^<>"'f]++|"[^"]{0,2000}+"|'[^']{0,2000}+'|f(?!ormaction)|(?<=[-\w])f)*+formaction\s*=\s*["']?http:\/\/#{PUBLIC_HOST}/i) }

        # A javascript: URL in an executable attribute — a client-side script sink. The negative
        # lookahead drops the ubiquitous no-op forms (javascript:void(0), javascript:;), a bare
        # value or comment, the browser's own navigation calls and the ASP.NET postback every
        # WebForms link is, each of which must be the whole URL. A comment holding a `%` is not one:
        # a decoded newline ends it. React writes a `throw` into a form that it submits itself.
        class_getter inline_js_uri : Regex do
          Utf8.tolerant(/(?<![-\w])(?:href|src|action|formaction)\s*=\s*(?:["']\s{0,20})?javascript:
            (?!(?:\s|%20)*+(?:\(?void|;|"|'
              |(?:(?:return\s+)?(?:true|false)|undefined|null|0|\{\}|\/\*\*\/|\#
                |(?:(?:window|self|top|parent|document)\.)?(?:history\.(?:back|forward|go)|print|close|(?:location|history)\.reload)\(\s*+-?+\d?+\s*+\))?\s*+;?+\s*+["'>]
              |throw\s+new\s+Error\(
              |\/\/[^"'%<>\r\n]{0,1000}+["'>]
              |__doPostBack\((?:'|&\#39;)[^"'&<>]*(?:'|&\#39;)\s*,|WebForm_DoPostBackWithOptions\())/xi)
        end
        # An <a target="_blank"> tag; reverse-tabnabbing risk unless it carries rel=noopener.
        class_getter anchor_blank : Regex { Utf8.tolerant(/<a\b[^>]*(?<![-\w])target\s*=\s*["']?_blank\b[^>]*>/i) }
        # The rel token that defuses it. Matched case-INSENSITIVELY: ANCHOR_BLANK is /i, so it
        # happily matched `<a TARGET="_blank" REL="NOOPENER">`, and the suppression test was a
        # case-SENSITIVE `includes?` that then failed to recognise the very rel that made the tag
        # safe — a guaranteed false positive on any uppercase markup.
        class_getter rel_noopener : Regex { /\bno(?:opener|referrer)\b/i }

        # Cheap gates for the HTML sink checks, each a NECESSARY condition of the regex(es) it
        # guards: the five mixed-content/insecure-form patterns all contain `http://`, and
        # ANCHOR_BLANK contains `_blank`. Both are /i, so these are too.
        #
        # These are REGEXES. They were `AsciiBytes.contains_ci?` byte scans, chosen over
        # `String#includes?` because that one is case-SENSITIVE — but the interesting property
        # was never allocation, it was scan speed, and `contains_ci?` is a naive O(hay·needle)
        # walk just like `includes?`. Over the 200 KiB `client_body_text` these read, a clean
        # page measured: `http://` 123.0µs → 56.9µs as a regex, `_blank` 91.3µs → 50.1µs. PCRE2
        # memchr-skips a plain literal and an `/i` literal costs the same as a case-sensitive one,
        # so the regex is both faster AND keeps the case-insensitivity that ruled `includes?` out.
        #
        # This is specific to a BODY-SIZED, already-scrubbed subject. `AsciiBytes` is still the
        # right tool where the sibling rules use it — a Content-Type or a request target, where
        # the input is short (so the naive scan never gets going) or possibly INVALID UTF-8, on
        # which PCRE2 raises outright.
        #
        # `javascript:` is the same kind of literal for INLINE_JS_URI, whose attribute-name
        # alternation leaves PCRE no byte to skip on: 22.2µs over an 18 KB page, 0.6µs gated.
        class_getter js_uri_gate : Regex { Utf8.tolerant(/javascript:/i) }
        class_getter http_gate : Regex { Utf8.tolerant(/http:\/\//i) }
        # The end of a `src=http://`, which both `src` patterns need and most pages that link to
        # http:// lack. Without its `s`: under /i that is also U+017F, and PCRE then skips nothing.
        class_getter src_gate : Regex { Utf8.tolerant(/rc\s*=\s*["']?http:\/\//i) }
        class_getter blank_gate : Regex { Utf8.tolerant(/_blank/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          content_type = ctx.ct_low
          return check_served_file(ctx, acc, content_type) unless texty?(content_type)
          # The larger prefix, as `check_html_sinks` reads: a bundle's configuration is as often in
          # its second 64 KiB as in its first, and past the client cap in a long one.
          client = (ctx.client_body_text || ctx.body_text).presence || return
          whole = ctx.long_script_text || client
          # `body_text` is the front of `whole`, so what is not in there is not in `body_text` either. The
          # checks that read it ask the sieve first: of a long script it is one more copy.
          sieve = ctx.sieve
          if !scripty?(content_type)
            check_private_ip(ctx, acc, ctx.html? ? client : ctx.body_text || client)
          elsif sieve.may?(BodyLeaks.script_ip_needle)
            check_private_ip(ctx, acc, whole, BodyLeaks.script_ip)
          end
          check_errors(ctx, acc, sieve, error_status(ctx, resp.status))
          check_values(ctx, acc, whole, whole.same?(client) ? nil : client, sieve)
          check_html_sinks(ctx, acc, client) if ctx.html?
        end

        # GraphQL and JSON-RPC answer an error with a 200, and say so in the body.
        class_getter json_error : Regex do
          Utf8.tolerant(/\A\s*+(?:\[\s*+)?\{\s*+(?:"errors"\s*+:\s*+\[\s*+\{|"data"\s*+:[\s\S]*?,\s*+"errors"\s*+:\s*+\[\s*+\{\s*+"(?:message|path|locations|extensions)"|(?:"(?:jsonrpc|id)"\s*+:\s*+[^,{\[]{1,80},\s*+){1,2}"error"\s*+:\s*+\{)/)
        end

        private def error_status(ctx : Context, status : Int32) : Int32
          return status unless status < 400 && Gori::MediaType.json_document?(ctx.content_type)
          ctx.sieve.may?(BodyLeaks.json_error) && BodyLeaks.json_error.matches?(ctx.body_text || "") ? 500 : status
        end

        private def check_errors(ctx : Context, acc : Array(Detection), sieve : TextSieve::Sieve, status : Int32) : Nil
          # Report EVERY distinct error-signature / secret TYPE present, not just the
          # first: a body leaking both a Java exception and a Go panic (or an AWS key
          # AND a GitHub token) previously surfaced only the earliest array entry, so
          # every other distinct disclosure in the same body was silently missed.
          # NOTE: each pattern is scanned individually on purpose — every one carries a
          # distinctive literal anchor (AKIA / -----BEGIN / Traceback / ORA- / goroutine …)
          # that PCRE's first-byte optimization uses to skip a clean body in ~memchr time.
          # A single `Regex.union` alternation is ~5× SLOWER (measured, bench/probe_bench):
          # it defeats that per-pattern prefilter, so the loop stays.
          # One kind of error once, though two of its spellings are there.
          seen = nil.as(Array(String)?)
          scripty = scripty?(ctx.ct_low)
          BodyLeaks.error_signatures.each do |(pat, label, shown, gate, needs)|
            next unless sieve.admits?(needs)
            next if !shows?(shown, status, scripty) || seen.try(&.includes?(label))
            text = ctx.body_text || return
            next unless disclosed?(pat, gate, text, sieve)
            next if shown.message? ? only_said?(ctx, pat, text, label, status) : shown.on_error? && only_named?(ctx, pat, text, label, status)
            (seen ||= [] of String) << label
            acc << error_leak(ctx, status < 300 && (shown.on_error? || quoted?(ctx, pat, text)), label)
          end
        end

        # Is it a name in a string of a script file: a library's list of the errors it knows, a site's text about code?
        # What an application answers as a script (`/dwr/call/…`, `/api/order?callback=cb`) may hold its own, and a frame
        # with its file and line is more than a name: webpack writes why a build failed into the script it serves.
        private def only_named?(ctx : Context, pat : Regex, text : String, label : String, status : Int32) : Bool
          status < 300 && !label.ends_with?("frame") && label != "Python traceback" && ctx.js? && BodyLeaks.script_file.matches?(Utf8.subject(ctx.row.target)) && quoted?(ctx, pat, text)
        end

        class_getter script_file : Regex { /\A[^?#]*\.(?:[cm]?jsx?|tsx?|vue|svelte)(?:\?(?!.*(?:callback|jsonp)=)|\z)/i }

        # Does a script of the page hold the sentence, or an application say it of its own user?
        private def only_said?(ctx : Context, pat : Regex, text : String, label : String, status : Int32) : Bool
          return true if ctx.html? && !pat.matches?(Passive.without_scripts(text))
          label == "SQL Server error" && status < 500 && !BodyLeaks.sql_server.matches?(text)
        end

        # What stands beside `Login failed for user 'ann'` when the server of a database says it.
        class_getter sql_server : Regex { Utf8.tolerant(/SQL ?Server|SqlClient|SQLSTATE|ODBC|OLE DB|mssql|Cannot open database/i) }

        # An article's, and no page whose own title is where the error broke out.
        class_getter page_title : Regex { Utf8.tolerant(/<title\b[^<>]{0,200}>(?!\n(?:PHP )?(?:Warning|Notice|Deprecated|Fatal error|Parse error): )([^<]{1,1000})/i) }

        # JSON or one call with JSON (JSONP) that is served as a script, and what PHP printed in front of one.
        class_getter data_script : Regex do
          Utf8.tolerant(/\A\s*+(?:\{\s*+"|\[\s*+[{\["]|(?:\/\*\*\/\s*+)?(?!(?:webpack|wpJsonp|define\b|require(?:js)?\b|System\b|import\b|[\w$.]{0,60}(?:setIndex|[mM]essages|[lL]ocales?|[tT]ranslations?|register)\())(?:typeof [\w$.]{1,80} === 'function' && )?[\w$.]{1,80}\(\s*+(?:[{\[]\s*+["{\[]|\{\s*+(?:error|err|message|msg|result|success|status|code|ok)\s*+:)|<(?:br|b)\b|(?:PHP )?(?:Warning|Notice|Deprecated|Fatal error|Parse error): )/)
        end

        # Is what `pat` finds in this answer only written about? In a page it stands in a sample of code or heads
        # an article, in a script it is text of the application, and Markdown is all prose.
        private def quoted?(ctx : Context, pat : Regex, text : String) : Bool
          return !BodyLeaks.data_script.matches?(text) && !pat.matches?(JsScan.strip(text)) if ctx.js?
          return MediaType.essence(ctx.content_type) == "text/markdown" unless ctx.html?
          return true if BodyLeaks.page_title.match(text).try { |m| pat.matches?(m[1]) }
          !pat.matches?(Passive.without_samples(text))
        end

        # Would an answer of this status and type show what a signature of the kind `shown` finds? A script
        # carries messages of its own.
        private def shows?(shown : Shown, status : Int32, scripty : Bool) : Bool
          return !shown.error_only? && !shown.message? if status < 400
          !(scripty && shown.message?)
        end

        class_getter named_needs : TextSieve::Needs { TextSieve.needs(NamedSecret.literal) }
        class_getter basic_needs : TextSieve::Needs { TextSieve.needs(NamedSecret.basic) }
        class_getter google_needs : TextSieve::Needs { TextSieve.needs(Secrets.google_api_key[0]) }
        class_getter jwt_needs : TextSieve::Needs { TextSieve.needs(Secrets.jwt[0]) }

        private def check_public_tokens(ctx : Context, acc : Array(Detection), text : String, sieve : TextSieve::Sieve) : Nil
          # A Google API key is made to be shipped in a page (see Secrets.google_api_key).
          acc << leak(ctx, "google_api_key_in_body", "Google API key in a response body",
            Store::Severity::Low, nil) if sieve.admits?(BodyLeaks.google_needs) && Secrets.google_api_key[0].matches?(text)
          return unless sieve.admits?(BodyLeaks.jwt_needs) && Secrets.jwt[0].matches?(text)
          # A Supabase project has two keys, both of them JWTs. The `anon` one is for the page; the
          # `service_role` one passes over every row-level policy.
          scanned = 0
          text.scan(Secrets.jwt[0]) do |m|
            if SecretInUrl.supabase_role?(m[0], "service_role")
              acc << leak(ctx, "secret_in_body", "Credential/secret disclosed in response body",
                Store::Severity::High, "Supabase service_role key")
              break
            end
            break if (scanned += 1) >= MAX_JWTS
          end
          # A JWT is reported separately at Info, NOT as a High `secret_in_body`: shipping the
          # client its own token is the normal design, not a disclosure (see Secrets.jwt).
          acc << leak(ctx, "jwt_in_body", "JSON Web Token in a response body",
            Store::Severity::Info, nil)
        end

        MAX_JWTS = 32

        # What a web server sends for a file it has no better type for, or a key, config or script by
        # its extension. Such a body is read for credentials alone, and only when it is text: a
        # binary download fails on its first bytes.
        # `binary/octet-stream` is what S3 gives an object uploaded with no type, `application/x-trash`
        # what Debian gives a `.bak`.
        FILE_TYPES = Set{"application/octet-stream", "binary/octet-stream", "application/x-trash",
                         "application/x-httpd-php", "application/x-x509-ca-cert", "application/x-pem-file",
                         "application/pkcs8", "application/x-yaml", "application/yaml", "application/toml",
                         "application/x-sh", "application/sql", "application/x-sql", "application/x-httpd-php-source"}

        private def check_served_file(ctx : Context, acc : Array(Detection), low : String?) : Nil
          return unless low && FILE_TYPES.includes?(Gori::MediaType.essence(low))
          text = ctx.text_file_body
          check_secrets(ctx, acc, text, ctx.sieve) if text
        end

        # `JSON.parse('{\u0022key\u0022:\u0022…')`: how Laravel's `@js` and Django's `escapejs` write JSON into a
        # script, and .NET a string inside of JSON. A digit stands right in front of the value there, which is
        # no start of a word.
        class_getter escaped_quote : Regex { Utf8.tolerant(/\\u0022/) }

        # `whole`, or a copy of it without such escapes, read for credentials; `client` is its front, when
        # that is shorter.
        private def check_values(ctx : Context, acc : Array(Detection), whole : String, client : String?, sieve : TextSieve::Sieve) : Nil
          names = sieve.admits?(BodyLeaks.named_needs) ? NamedSecret.names(ctx, whole) : [] of String
          names << NamedSecret::BASIC if sieve.admits?(BodyLeaks.basic_needs) && NamedSecret.basic?(ctx, whole)
          if sieve.may?(BodyLeaks.escaped_quote) && BodyLeaks.escaped_quote.matches?(whole)
            # A quote put back into a string (`"55\u0022 TV"`) turns code and strings around behind it, so the
            # ones that were not escaped are left out for a name, and the code sample of a guide with them.
            given = BodyLeaks.unescaped(whole, own_quotes: false)
            whole = BodyLeaks.unescaped(whole)
            sieve = TextSieve.read(whole)
            names |= NamedSecret.names(ctx, given, members: true) if sieve.admits?(BodyLeaks.named_needs)
          end
          ctx.attribute_json.try { |json| names |= NamedSecret.names(ctx, json, members: true, html: false) }
          check_secrets(ctx, acc, whole, sieve)
          flag_named_secrets(ctx, acc, names)
          check_public_tokens(ctx, acc, client || whole, sieve)
        end

        # The marks around and inside of a value that these escape.
        MARKS = {"22" => '"', "27" => '\'', "24" => '$', "2b" => '+', "2d" => '-', "2f" => '/', "3a" => ':', "3d" => '='}
          .to_h { |hex, mark| {hex.to_u8(16), mark.ord.to_u8} }

        # `text` with each `\u00XX` of a mark undone. A quote stays an escaped one with `inner`.
        def self.unescaped(text : String, *, own_quotes : Bool = true, inner : Bool = false) : String
          text = text.gsub(QUOTES) unless own_quotes
          bytes = text.to_slice
          String.build(bytes.size) do |io|
            from = seek = 0
            while (at = bytes.index('\\'.ord.to_u8, seek)) && at + 6 <= bytes.size
              seek = at + 1
              next unless bytes[at + 1, 3] == U00 && (mark = MARKS[hex_pair(bytes, at + 4)]?)
              io.write(bytes[from, at - from])
              io << '\\' if inner && mark == '"'.ord
              io.write_byte(mark)
              from = seek = at + 6
            end
            io.write(bytes[from..])
          end
        end

        U00    = "u00".to_slice
        QUOTES = {'"' => ' ', '\'' => ' ', '`' => ' '}

        private def self.hex_pair(bytes : Bytes, at : Int32) : UInt8
          high, low = {bytes[at], bytes[at + 1]}.map(&.unsafe_chr.to_i?(16))
          high && low ? (high * 16 + low).to_u8 : 0_u8
        end

        private def check_secrets(ctx : Context, acc : Array(Detection), text : String, sieve : TextSieve::Sieve) : Nil
          Secrets.patterns.each do |(pat, label, gate, needs)|
            next unless sieve.admits?(needs) && Secrets.disclosed?(pat, gate, text)
            severity = Store::Severity::High
            if label == Secrets::AWS_KEY_ID && issues_credentials?(ctx.host) && !BodyLeaks.long_term_key.matches?(text)
              severity, label = Store::Severity::Low, "temporary AWS credentials"
            end
            acc << leak(ctx, "secret_in_body", "Credential/secret disclosed in response body", severity, label)
          end
        end

        # Not `secret_in_body`: nobody but the name says what it opens, and it is dismissed on its own.
        private def flag_named_secrets(ctx : Context, acc : Array(Detection), names : Array(String)) : Nil
          return if names.empty?
          acc << leak(ctx, "named_secret_in_body", "Value named as a secret in a response body",
            ctx.html? && !ctx.anonymous? ? Store::Severity::Low : Store::Severity::Medium, names.join(", "))
        end

        class_getter long_term_key : Regex { Utf8.tolerant(/\bAKIA[0-9A-Z]{16}\b/) }

        # AWS's own endpoints for temporary credentials. A browser signed in through Cognito asks
        # them for its keys, so the answer is what it asked for; what the role allows is still worth
        # a look. The same keys from any other host (a metadata service read through the
        # application) are a leak.
        private def issues_credentials?(host : String) : Bool
          host = host.downcase
          (host.starts_with?("cognito-identity.") || host.starts_with?("sts.")) &&
            (host.ends_with?(".amazonaws.com") || host.ends_with?(".amazonaws.com.cn"))
        end

        # A page that is not an error may only be showing somebody's trace; what a redirect holds, nobody was
        # meant to see. The store keeps the title of the highest severity seen, so a real error page on the same host replaces this one.
        private def error_leak(ctx : Context, quoted : Bool, label : String) : Detection
          if quoted
            leak(ctx, "error_stack_leak", "Error/stack trace in a non-error response (may be quoted)", Store::Severity::Low, label)
          else
            leak(ctx, "error_stack_leak", "Error/stack trace disclosed", Store::Severity::Medium, label)
          end
        end

        private def disclosed?(pattern : Regex, prefilter : Regex?, text : String, sieve : TextSieve::Sieve) : Bool
          (prefilter.nil? || (sieve.may?(prefilter) && prefilter.matches?(text))) && pattern.matches?(text)
        end

        # What the ranges themselves are called (`10.0.0.0/8`) and where they end, which no host has for an address. Also
        # the network of a home and that of Docker, which a guide to either shows.
        NETWORK_NAMES = Set{"10.0.0.0", "172.16.0.0", "192.168.0.0", "10.255.255.255", "172.31.255.255", "192.168.255.255",
                            "192.168.1.0", "172.17.0.0"}
        # Of a field that shows how to fill it in: `placeholder="e.g. 192.168.1.10"`, `such as 10.0.0.5`.
        class_getter example_before : Regex { Utf8.tolerant(/\bplaceholder\\?["']?\s{0,4}[:=]\s{0,4}\\?["'][^"'<>]{0,60}\z|(?:\be\.\s?g\.|\bex\.|\bexample:|\bsuch as|예\s?[):])[\s,:]{0,4}(?:<\w{1,8}>)?["'(]?(?:https?:\\?\/\\?\/)?\z/i) }

        # In a script most dotted numbers are versions and drawings. One counts as the host of a URL that a string
        # opens with (`"http://10.47.58.98/search"`), or behind a key that says so (`TS_HOST = '10.1.4.2'`).
        # Each also needs one of these, which the sieve can look for.
        class_getter script_ip_needle : Regex { Utf8.tolerant(/:\/\/10\.|:\/\/172\.|:\\\/\\\/10\.|:\\\/\\\/172\.|192\.168\.|"10\.|'10\.|`10\.|"172\.|'172\.|`172\./) }
        class_getter script_ip : Regex { Utf8.tolerant(/(?<=["'`\/])(?:10(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}|172\.(?:1[6-9]|2\d|3[01])(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){2}|192\.168(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){2})(?=[:"'`\/?#\\])/) }
        class_getter script_host : Regex { Utf8.tolerant(/(?:["'`](?:https?|wss?):(?:\/\/|\\\/\\\/)|(?:(?<!local)host(?:_?name|_?ip|_?addr(?:ess)?)?|server(?:_?ip|_?addr(?:ess)?|_?name|_?url)?)\\?["']?\s{0,40}[:=]\s{0,40}\\?["'`])\z/i) }
        # Of a field's or a schema's sample (`example: "http://10.1.2.80"`).
        class_getter script_sample : Regex { Utf8.tolerant(/(?:placeholder|examples?|sample|hint|helper_?text|tooltip|description)\\?["']?\s{0,4}[:=,(\[]{1,2}\s{0,4}["'`][^"'`]{0,12}\z/i) }
        # What routers, emulators and manuals call themselves, on any network.
        class_getter usual_address : Regex { /\A(?:192\.168\.[01]\.(?:1|2|10|100|101|254)|10\.0\.0\.(?:1|2|5|10|100|138)|10\.0\.[23]\.2|172\.1[67]\.0\.[12]|192\.168\.(?:33\.10|49\.2|56\.1|56\.10|56\.101|99\.100))\z/ }

        # Has it nothing but the look of an address, there in a script? A `.0` at its end is a network's, or a version's.
        private def no_host?(before : String, address : String) : Bool
          !BodyLeaks.script_host.matches?(before) || address.ends_with?(".0") || BodyLeaks.script_sample.matches?(before) ||
            BodyLeaks.usual_address.matches?(address)
        end

        private def check_private_ip(ctx : Context, acc : Array(Detection), text : String, pattern : Regex = BodyLeaks.private_ip) : Nil
          page = ctx.html? && (ctx.response.try(&.status) || 0) < 400
          # A manual's code shows somebody's network, not this one.
          plain = page && pattern.matches?(text) ? Passive.without_samples(text) : text
          known = KnownAddresses.new(ctx)
          found = nil.as(String?)
          each_address(plain, pattern, page) do |address|
            break if known.full?
            break found = address unless known.includes?(address)
          end
          found ||= code_address(text, known) unless plain.same?(text)
          acc << leak(ctx, "private_ip_leak", "Private IP address disclosed", Store::Severity::Low, found) if found
        end

        # The flow's own address is not a disclosure: an intranet app served from `https://10.20.0.15` links its own
        # pages by that address. Nor is one that the request had.
        private class KnownAddresses
          def initialize(@ctx : Context)
            @own = @ctx.host.downcase
            @asked = Set(String).new
          end

          def full? : Bool
            @asked.size >= MAX_ASKED
          end

          def includes?(address : String) : Bool
            return true if address == @own || @asked.includes?(address)
            sent = @sent ||= BodyLeaks.sent(@ctx)
            return false unless BodyLeaks.names?(sent, address)
            @asked << address
            true
          end

          @sent : String?
        end

        # A `<code>` with an address and no more in it: a page that shows the state of something writes its values so
        # (`Pod IP: <code>10.244.1.17</code>`), where a manual has the whole command.
        class_getter code_cell : Regex { Utf8.tolerant(/<code(?:\s[^<>]{0,200})?>\s*(?:[a-z][a-z\d+.:\-]{1,30}:\/\/)?(?:[\w.\-]{1,32}@)?(?=1)((?:10|172|192)(?:\.\d{1,3}){3})(?::\d{1,5})?(?:\/[^\s<>]{0,200})?\s*<\/code/i) }

        private def code_address(text : String, known : KnownAddresses) : String?
          bytes = text.to_slice
          left = MAX_ADDRESSES
          text.scan(BodyLeaks.code_cell) do |m|
            return if (left -= 1) < 0 || known.full?
            address = m[1]
            next if address.ends_with?(".0") || !BodyLeaks.private_ip.matches?(address) || NETWORK_NAMES.includes?(address) || BodyLeaks.usual_address.matches?(address)
            from = {m.byte_begin(0) - VERSION_WINDOW, 0}.max
            return address unless version_context?(Utf8.text(bytes[from, m.byte_begin(0) - from])) || known.includes?(address)
          end
          nil
        end

        # The addresses of `text` that are one. A 4-part software/assembly version
        # (e.g. "File version 10.0.1.2", {"version":"10.0.0.0"}) also collides with 10.0.0.0/8,
        # so a candidate immediately preceded by a version-context word is passed over.
        private def each_address(text : String, pattern : Regex, page : Bool, & : String ->) : Nil
          bytes = text.to_slice
          script = !pattern.same?(BodyLeaks.private_ip)
          drawn = nil.as(Bool?)
          # What the text has once called a version is one wherever it stands, but for the host of a URL or of a port.
          told = Set(String).new
          left = MAX_ADDRESSES
          text.scan(pattern) do |m|
            break if (left -= 1) < 0
            next if NETWORK_NAMES.includes?(m[0])
            # Only the few bytes BEFORE the match decide version-context; slice a bounded window
            # off the match's BYTE index rather than m.pre_match (which allocates the whole
            # prefix — over a body full of version-shaped candidates that is O(n²) transient
            # memory) or `m.begin` (a char index, which re-walks a non-ASCII body per candidate).
            # `Utf8.text` repairs a window cut mid-character.
            start = m.byte_begin(0)
            from = {start - VERSION_WINDOW, 0}.max
            before = Utf8.text(bytes[from, start - from])
            next if script && no_host?(before, m[0])
            stop = m.byte_end(0)
            next if version?(m[0], before, bytes, stop, page, told) || explained?(m[0], before, bytes, stop, page)
            path = path_data?(before, bytes, stop)
            drawn = BodyLeaks.drawing.matches?(text) if path && drawn.nil?
            yield m[0] unless path && drawn
          end
        end

        # Is it a version, by the word in front of it or because it was `told` before?
        private def version?(address : String, before : String, bytes : Bytes, stop : Int32, page : Bool, told : Set(String)) : Bool
          return true if told.includes?(address) && !before.ends_with?('/') && !port?(bytes, stop)
          return false unless version_context?(before) || (page && released?(address, before, bytes, stop))
          told << address
          true
        end

        # A version has none: `10.20.30.40:22`.
        private def port?(bytes : Bytes, stop : Int32) : Bool
          bytes[stop]? == ':'.ord && !!bytes[stop + 1]?.try { |byte| '0'.ord <= byte <= '9'.ord }
        end

        # Do the bytes around it say that it is a file's version, a sample or, on a `page`, what a manual writes?
        private def explained?(address : String, before : String, bytes : Bytes, stop : Int32, page : Bool) : Bool
          BodyLeaks.example_before.matches?(before) || file_version?(before, bytes, stop) ||
            (page && told?(address, before, bytes, stop))
        end

        # How many are looked at: a body of nothing else would hold the scan up.
        MAX_ADDRESSES = 2000

        # A page that tells how to set something up writes a whole network (`192.168.10.0/24`), or the address a router
        # has out of the box. The file of a release has its version in its name (`jdk-10.0.2.1-linux.tar.gz`).
        class_getter network_behind : Regex { Utf8.tolerant(/\A\/(?:[12]?\d|3[0-2])(?!\.?\w|\/)/) }
        class_getter place_behind : Regex { Utf8.tolerant(/\A(?::\d|\/\w)/) }
        class_getter field_before : Regex { Utf8.tolerant(/\bvalue\s?=\s?["']?\z/i) }
        # Where a script or a form sends something (`api:'http://192.168.0.1'`). A manual has it in a link.
        class_getter origin_before : Regex { Utf8.tolerant(/(?<!\bhref=)["'`]\s?(?:https?|wss?):(?:\/\/|\\\/\\\/)\z/i) }
        class_getter release_before : Regex { Utf8.tolerant(/[A-Za-z]\d{0,2}[\-_]v?\z/) }
        class_getter release_behind : Regex { Utf8.tolerant(/\A(?:[\-_+.][\w.\-+]{0,60})?\.(?:zip|exe|msi|dmg|pkg|deb|rpm|jar|war|tar|tgz|t?gz|bz2|xz|7z|apk|ipa|iso|img|run|whl|gem|nupkg)\b/) }
        ROUTERS = Set{"192.168.0.1", "192.168.1.1"}

        private def told?(address : String, before : String, bytes : Bytes, stop : Int32) : Bool
          behind = Utf8.text(bytes[stop, {FILE_WINDOW, bytes.size - stop}.min])
          return true if address.ends_with?(".0") && BodyLeaks.network_behind.matches?(behind)
          ROUTERS.includes?(address) && !BodyLeaks.place_behind.matches?(behind) && !BodyLeaks.field_before.matches?(before) &&
            !BodyLeaks.origin_before.matches?(before)
        end

        private def released?(address : String, before : String, bytes : Bytes, stop : Int32) : Bool
          address.starts_with?("10.") && BodyLeaks.release_before.matches?(before) &&
            BodyLeaks.release_behind.matches?(Utf8.text(bytes[stop, {FILE_WINDOW, bytes.size - stop}.min]))
        end

        # What the request itself says, in its target, its body and the `headers`: an answer discloses no host and
        # no address that it was asked about (`/ping?host=10.0.0.9`).
        def self.sent(ctx : Context, headers = Tuple.new) : String
          text = String.build do |io|
            io << ctx.req.target << '\n' << ctx.request_body_text
            headers.each { |header| io << '\n' << ctx.req.headers.get?(header) }
          end
          Utf8.subject(text.includes?('%') ? URI.decode(text) : text)
        end

        # Is the host or address `name` in it, and not as a part of another?
        def self.names?(sent : String, name : String) : Bool
          Utf8.tolerant(/(?<![\w.\-])#{Regex.escape(name)}(?![\w\-]|\.\w)/i).matches?(sent)
        end

        # How many addresses that the request had are looked past.
        MAX_ASKED = 16

        # An SVG path runs its numbers together (`l7.09,3.58,10.63.18.84-1.11,1.02`): a fraction stands on
        # either side, as it may in a table of measurements, so the text has to have a path at all.
        class_getter drawing : Regex { Utf8.tolerant(/<(?:path|svg)\b|u003[cC](?:path|svg)\b|\bd\\?["']?\s*[:=]\s*\\?["'`][Mm]|["'`]\s*[Mm]\s?-?\.?\d/) }
        class_getter fraction_before : Regex { Utf8.tolerant(/\.\d+[, \-]\z/) }
        # Two may be run together there as well (`10.78.46.22 1.24.59`), four numbers are an address. Or a whole number
        # comes first, in the short way that only a path is written (`10.7.5.4-1,.8`): a log has `10.7.5.4 200 0.8`.
        class_getter fraction_behind : Regex { Utf8.tolerant(/\A(?:(?:[, ]-?|-)\d*\.\d++(?:\.\d++)?|(?:-\d{1,4}(?:[, ]-?|-)\d*|[, ]-?\d{1,4}(?:-\d*|[, ]-?))\.\d++(?:\.\d++)?)(?![.\d])/) }

        # Otherwise the path has to stand in front of it (`path_before`), and go on behind: with a number, as the angle
        # of an arc whose two radii are run together (`a.75.75 0 01-1.496.106`), or with its next command.
        class_getter path_behind : Regex { Utf8.tolerant(/\A[, ]?(?:-?\.?\d|[MmLlHhVvCcSsQqTtAaZz][ ]?[\d.\-Mm"'])/) }

        # `/libs/player/10.2.4.1/player.min.js`: the directory of a release, `10.13.0.5-release_5314` too.
        class_getter dir_before : Regex { Utf8.tolerant(/(?<![\/:\\])\\?\/\z/) }
        # An image server takes the host behind its size: `/unsafe/300x200/10.0.0.5/uploads/cat.jpg`.
        class_getter proxied : Regex { Utf8.tolerant(/\/(?:proxy|unsafe|fetch|\d{0,5}x\d{0,5})\\?\/\z/i) }
        # Of a picture any size will do, and an image host may stand in front: `/resize/300/10.0.0.5/uploads/cat.jpg`.
        class_getter sized : Regex { Utf8.tolerant(/(?:\/(?:remote|\d{1,5}|[a-z]{1,2}_[\w.]{1,20}(?:,[a-z]{1,2}_[\w.]{1,20}){0,8})|\/\/(?:i\d|ima?ge?s?|thumb|resize)[\w.\-]{1,100})\\?\/\z/i) }
        class_getter picture_behind : Regex { Utf8.tolerant(/\A\\?\/[\w.\-\/\\]{1,90}\.(?:png|jpe?g|gif|webp|avif)\b/i) }
        class_getter dir_behind : Regex { Utf8.tolerant(/\A(?:-[A-Za-z][\w.\-]{1,30})?\\?\/[\w.\-\/\\]{1,90}\.(?:m?js|css|map|woff2?|png|svg|jpe?g|gif|webp|wasm|json|zip|exe|dmg|msi)\b/) }

        private def file_version?(before : String, bytes : Bytes, stop : Int32) : Bool
          return false if !BodyLeaks.dir_before.matches?(before) || BodyLeaks.proxied.matches?(before)
          behind = Utf8.text(bytes[stop, {FILE_WINDOW, bytes.size - stop}.min])
          BodyLeaks.dir_behind.matches?(behind) && !(BodyLeaks.sized.matches?(before) && BodyLeaks.picture_behind.matches?(behind))
        end

        FILE_WINDOW = 100

        private def path_data?(before : String, bytes : Bytes, stop : Int32) : Bool
          behind = Utf8.text(bytes[stop, {PATH_NUMBER_WINDOW, bytes.size - stop}.min])
          (BodyLeaks.fraction_before.matches?(before) && BodyLeaks.fraction_behind.matches?(behind)) ||
            (BodyLeaks.path_behind.matches?(behind) && BodyLeaks.path_before.matches?(before))
        end

        # What an arc stands behind: the path from its start, or nothing but its commands and numbers.
        class_getter path_before : Regex { Utf8.tolerant(/(?:["'`(]\s*+[Mm]\s?-?\.?\d[MmLlHhVvCcSsQqTtAaZz\d\s.,\-]*+|(?=[\d\s.,\-]*+[MmLlHhVvCcSsQqTtAaZz])[MmLlHhVvCcSsQqTtAaZz\d\s.,\-]{60,}+)\z/) }

        PATH_NUMBER_WINDOW = 24

        # HTML-only client-side sink checks: mixed content (active/passive), insecure form
        # actions, javascript: URLs, and reverse-tabnabbing links. Split out of check so each
        # method stays under the complexity budget.
        #
        # These read `client_body_text` (CLIENT_BODY_CAP, 256 KiB), NOT the 64 KiB `body_text`
        # the leak scans above use. A tag is a tag wherever it sits in the document, and the
        # sibling rule that walks the very same tags — Sri — has always read the larger prefix:
        # on a 120 KiB page that split reported the unhashed third-party <script> and stayed
        # silent about the plain-http one beside it. The larger text costs no extra decode (it
        # is one slice of the same shared buffer, already materialised for every HTML flow by
        # the client-side rules), so only the SCAN grows — and the checks whose own pattern
        # cannot anchor gate on a cheap literal regex first, which pays that back on a clean page.
        #
        # The leak scans (private IP / error / secret) deliberately stay on the 64 KiB prefix:
        # that is the shared BODY_CAP every non-client rule works from, and widening a content
        # scan is a different, measurable trade from widening a tag scan.
        private def check_html_sinks(ctx : Context, acc : Array(Detection), text : String) : Nil
          check_mixed_content(ctx, acc, text) if ctx.scheme == "https" && found?(ctx, BodyLeaks.http_gate, text)
          # Read again without scripts and code that is only shown, once there is a hit: a loader's
          # `frame.src="javascript:…"` is no attribute.
          markup = nil.as(String?)
          if found?(ctx, BodyLeaks.js_uri_gate, text) && BodyLeaks.inline_js_uri.matches?(text)
            markup = Passive.markup(text)
            flag_inline_js_uri(ctx, acc) if in_tag?(markup)
          end
          if found?(ctx, BodyLeaks.blank_gate, text) && opens_other_site?(ctx, text) && opens_other_site?(ctx, markup || Passive.markup(text))
            flag_reverse_tabnabbing(ctx, acc)
          end
        end

        private def found?(ctx : Context, pattern : Regex, text : String) : Bool
          ctx.sieve.may?(pattern) && pattern.matches?(text)
        end

        # Does an address of the kind stand in a tag, and not in a text about one (`&lt;a href="javascript:…"&gt;`)?
        private def in_tag?(markup : String) : Bool
          bytes = markup.to_slice
          read = 0
          markup.scan(BodyLeaks.inline_js_uri) do |m|
            return true if (read += 1) > 64
            from = at = m.byte_begin(0)
            floor = {at - 8_000, 0}.max
            # A `<` may stand in an attribute in front of it.
            12.times do
              break unless from > floor && (from = bytes[floor...from].rindex('<'.ord.to_u8).try(&.+(floor)))
              return true if BodyLeaks.open_tag.matches?(Utf8.text(bytes[from...at]))
            end
          end
          false
        end

        class_getter open_tag : Regex { Utf8.tolerant(/\A<[a-z](?:=[^"'\s<>][^\s<>]*+|[^"'<>]|"[^"]*+"|'[^']*+')*+\z/i) }

        # `[^<>]`, not `[^>]`: a body of unclosed `<meta` tags made each of them read to the end.
        class_getter upgrade_meta : Regex { Utf8.tolerant(/<meta\b(?=[^<>]*\bhttp-equiv\s*=\s*["']?Content-Security-Policy["'\s])[^<>]*\bupgrade-insecure-requests\b/i) }

        # The page has the browser fetch every `http://` sub-resource, and send every form, over
        # https instead (CSP `upgrade-insecure-requests`).
        private def upgrades_requests?(ctx : Context, text : String) : Bool
          header = ctx.response.try(&.headers.get_all("Content-Security-Policy"))
          return true if header && header.any?(&.downcase.includes?("upgrade-insecure-requests"))
          BodyLeaks.upgrade_meta.matches?(text)
        end

        # The three cleartext-subresource findings on an HTTPS page. Reached only once HTTP_GATE
        # has passed, so a page with no cleartext URL at all pays one literal PCRE pass (56.9µs
        # on a 200 KiB page) instead of five structural ones.
        private def check_mixed_content(ctx : Context, acc : Array(Detection), text : String) : Nil
          return if cleartext_targets(ctx, text).none?
          # A conditional comment for old IE is where many themes still name an `http://` script.
          # Taken out only after a hit, so a clean page is not copied.
          text = Passive.without_shown(Passive.without_comments(text))
          return if upgrades_requests?(ctx, text)
          active, passive, form = cleartext_targets(ctx, text)
          if active
            acc << Detection.new("mixed_content", Category::HEADERS, ctx.host, ctx.url,
              "Active mixed content (http:// sub-resource on an HTTPS page)", Store::Severity::Low, nil, ctx.fid)
          end
          if passive
            acc << Detection.new("mixed_passive", Category::HEADERS, ctx.host, ctx.url,
              "Passive mixed content (http:// image/media on an HTTPS page)", Store::Severity::Info, nil, ctx.fid)
          end
          if form
            acc << Detection.new("insecure_form_action", Category::HEADERS, ctx.host, ctx.url,
              "Form on an HTTPS page submits over cleartext http://", Store::Severity::Medium, nil, ctx.fid)
          end
        end

        # {active sub-resource, image or media, form} that name an `http://` URL.
        private def cleartext_targets(ctx : Context, text : String) : {Bool, Bool, Bool}
          src = found?(ctx, BodyLeaks.src_gate, text)
          active = (src && BodyLeaks.mixed_active.matches?(text)) || found?(ctx, BodyLeaks.mixed_active_link, text) ||
                   found?(ctx, BodyLeaks.mixed_active_object, text)
          form = found?(ctx, BodyLeaks.insecure_form, text) || found?(ctx, BodyLeaks.insecure_formaction, text)
          {active, src && BodyLeaks.mixed_passive.matches?(text), form}
        end

        # A target="_blank" anchor with no rel=noopener/noreferrer lets the opened page repoint
        # this tab via window.opener. Report once (grouped by code+host anyway).
        #
        # Info, not Low, and deliberately: every current browser has applied `noopener` implicitly
        # to `target="_blank"` for years (Chrome 88, Firefox 79, Safari 12.1), so the attack this
        # describes does not reproduce on anything a real user is running. What is left is a
        # markup-hygiene note that matters only for legacy embedded webviews — and an external
        # link is on nearly every page, so scoring it as a vulnerability buried the findings that
        # are one. Kept rather than deleted because the note is still true, and Info is the tier
        # this codebase already uses for it (mixed_passive, missing_referrer_policy).
        private def flag_reverse_tabnabbing(ctx : Context, acc : Array(Detection)) : Nil
          acc << Detection.new("reverse_tabnabbing", Category::HEADERS, ctx.host, ctx.url,
            "target=\"_blank\" link without rel=noopener", Store::Severity::Info, nil, ctx.fid)
        end

        private def flag_inline_js_uri(ctx : Context, acc : Array(Detection)) : Nil
          acc << Detection.new("inline_js_uri", Category::CLIENT, ctx.host, ctx.url,
            "javascript: URL in an HTML attribute", Store::Severity::Low, nil, ctx.fid)
        end

        # The address of a link, without its scheme when it has a host of its own.
        class_getter link_href : Regex { Utf8.tolerant(/(?<![-\w])href\s*+=\s*+["']?+\s*+(?:(?:https?:)?\/\/([^\/"'\s>?#]*)|[{<$%])/i) }

        # A link that may go to a page of someone else: not one of the site's own, to an address or to nothing.
        private def opens_other_site?(ctx : Context, text : String) : Bool
          text.scan(BodyLeaks.anchor_blank) do |m|
            next if BodyLeaks.rel_noopener.matches?(m[0]) || !(href = BodyLeaks.link_href.match(m[0]))
            host = href[1]? || return true # a template's
            return true unless host.partition(':')[0].compare(ctx.host, case_insensitive: true) == 0
          end
          false
        end

        private def leak(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String?) : Detection
          Detection.new(code, Category::INFOLEAK, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end

        private def texty?(low : String?) : Bool
          return true if low.nil? # unknown — be permissive (the scan is cheap)
          type = Gori::MediaType.essence(low) || return false
          return true if type.starts_with?("text/")
          return true if Gori::MediaType.json?(type) || Gori::MediaType.javascript?(type)
          return true if type == "application/xml" || type.ends_with?("+xml")
          type == "application/graphql" || type.ends_with?("+graphql") ||
            type == "application/x-www-form-urlencoded"
        end

        private def scripty?(low : String?) : Bool
          return false if low.nil?
          type = Gori::MediaType.essence(low) || return false
          Gori::MediaType.javascript?(type) || type == "text/css" || type == "application/css"
        end

        # True when a private-IP candidate is really a software/assembly VERSION: a version word
        # sits immediately before it (within a short window of the text preceding the match), e.g.
        # `File version 10.0.1.2` or `{"version":"10.0.0.0"}`. Keeps a genuine leak (`backend at
        # 10.0.0.5`) flagged while dropping the ubiquitous 4-part-version false positive.
        # The keyword must be the last token before the number (allowing quotes/`:`/`=`/space
        # separators, as in `version: 10.0.1.2` or `{"version":"10.0.0.0"}`) — an incidental
        # earlier mention ("Our firmware serves 10.0.0.5") must NOT suppress a genuine IP leak.
        # A cache buster is a version too, `/style.css?ver=10.4.2.1`.
        # Tags may stand between the two (`<dt>Version</dt><dd>10.2.4.1</dd>`), other words and the end of a
        # table's row may not.
        # `appVer`, `os_ver` and `verName` are one, `server` and `driver` are not.
        class_getter version_context : Regex do
          /(?:\bvers?(?=["'.:=_\-])\.?|(?:(?<=_)vers?|(?<![A-Za-z])ver(?-i:(?=Name|Cd|Code|No|Num|Str))|(?-i:(?<=[a-z\d])Ver?s?|(?<=[a-z\d]{2})VER))(?=["'.:=_\-]|(?-i:[A-Z]))|(?:>|firmware|software)\s*+ver\b|versions?|latest|build|release|assembly|revision|firmware|[?&;]v|버전|バージョン|版本)(?:[ _\-]?(?:name|number|num|no|string|str|id|code|cd)\.?)?(?:["'\s]content=|["'\s:=#]|\[(?:\s?"\d[\d.]{0,20}",){0,4}|&nbsp;|<\/?(?!tr\b)\w{1,10}[^<>]{0,60}>)*+\z/i
        end

        VERSION_WINDOW = 80

        private def version_context?(pre : String) : Bool
          BodyLeaks.version_context.matches?(pre)
        end
      end
    end
  end
end
