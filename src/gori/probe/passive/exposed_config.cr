require "./rule"
require "./secrets"
require "../../utf8"

module Gori
  module Probe
    module Passive
      # Server-side configuration and diagnostic artifacts served to the client (category
      # "infoleak"). These are not "a secret happened to appear in a page" — the sibling
      # `secret_in_body` rule covers that. This is the whole FILE being readable: a deployed
      # `.env`, a `.git/config`, a `phpinfo()` page, an `.htpasswd`, a Spring `/actuator/env`.
      # One of these is usually the shortest path from recon to credentials, and every one of
      # them is a deployment mistake rather than a code bug, so the finding is actionable on
      # its own.
      #
      # PRECISION over recall, deliberately. Every signature is anchored on the exact structural
      # shape the artifact has — `[core]` immediately followed by `repositoryformatversion`, a
      # `<title>phpinfo()</title>`, an Apache MD5 crypt hash — never on a keyword that a page
      # ABOUT the artifact would also carry. The FP that matters here is a tutorial, a docs
      # site, or a config reference showing the same text, and that is what the two-marker /
      # structural anchoring (the `directory_listing` pattern) is for.
      #
      # Every signature is anchored on a literal PCRE can skip a clean body on, and the scan is
      # bounded to the response's opening SCAN_PREFIX bytes — this rule reads the body of every
      # texty 2xx response.
      class ExposedConfig < Rule
        def info : RuleInfo
          RuleInfo.new("exposed_config", "Exposed configuration files",
            "Detects server files served to clients: .env, .git/config, phpinfo(), .htpasswd, wp-config, " \
            "Spring actuator env, database dumps, Terraform state, kubeconfig, cloud and registry credentials, and application logs.",
            Category::INFOLEAK)
        end

        PHPINFO      = "phpinfo() output"
        WP_CONFIG    = "wp-config.php credentials"
        ACTUATOR_ENV = "Spring actuator env"

        # {confirming pattern, evidence label, severity}.
        #
        # There is no separate prefilter, and that is a measured decision rather than an
        # omission. Each of these carried a `String#includes?` literal in front of it, on the
        # theory that a body which cannot match should never enter PCRE. Over the 16 KiB prefix
        # this rule actually scans, the guards cost ~35µs each while the patterns they guarded
        # cost ~7.6µs: five naive byte searches (~180µs on EVERY texty 2xx response) to save
        # ~38µs of PCRE. `String#includes?` is a naive O(n·m) walk; PCRE2 memchr-skips on the
        # literal each of these patterns already opens with or requires. Same finding as the
        # guards removed from `debug_mode_exposed`, `sourcemap`, `serialized_object` and
        # `directory_listing` — the rule is: do not hand-roll a prefilter in front of something
        # that already prefilters itself, and settle it by measurement, not by reasoning about
        # allocations.
        class_getter signatures : Array({Regex, String, Store::Severity}) do
          [
            # A `.git/config`: the `[core]` section header is immediately followed by the
            # repository format version. A prose mention of "[core]" cannot produce that pair, and
            # one that quotes the file (an advisory, an issue served as JSON) opens with its own text.
            {/\A\x{FEFF}?\s*+(?:[#;][^\n]*+\n\s*+)*+(?=\[)[\s\S]{0,4096}?\[core\][^\[]{0,80}repositoryformatversion\s*=/,
             ".git/config", Store::Severity::High},
            # phpinfo() output. The <title> is emitted by the function itself and is not something
            # a page merely DISCUSSING phpinfo would carry; the PHP Version table row confirms it.
            # PHP 8 puts its version in front (`PHP 8.2.12 - phpinfo()`).
            {/<title>(?:PHP [^<\s]{1,40} - )?phpinfo\(\)<\/title>/i,
             PHPINFO, Store::Severity::Medium},
            # An Apache/nginx password file: `user:$apr1$…` (or bcrypt / SHA-512 crypt). The hash
            # prefix is the anchor — a bare `user:password` line would match nothing here. Every line
            # up to it is a record too (`daemon:*:18375:…` in a shadow file, `{SHA}…:Bob Smith`) or a
            # comment, so a README or a compose file that quotes one is out.
            {/\A\x{FEFF}?(?:(?:(?:#|(?![#\s\-|:])[^\n:]*+:(?!\s))[^\n]*+|[ \t\r]*+)\n){0,400}?[\w.\-@][\w.\-@ ]{0,63}:(?:\$(?:apr1|2[aby]|[1567]|g?y)\$[^\s:]{8,}|\{S?SHA\}[A-Za-z0-9+\/]{27,}={0,2}[ \t]*\r?$)/m,
             ".htpasswd credentials", Store::Severity::High},
            # wp-config.php served as source instead of executed: the DB password define().
            # `wp-config-sample.php` ships with `password_here`, and one that asks the environment
            # (`getenv('DB_PASSWORD')`) holds none, unless it falls back to one. The keys that sign the cookies are as good.
            {/define\s*\(\s*\\?['"](?:DB_PASSWORD\\?['"]\s*,\s*+(?:base64_decode\s*\(\s*|getenv\s*\([^()\r\n]{1,80}\)\s*\?[:?]\s*|\$_(?:ENV|SERVER)\s*\[[^\[\]\r\n]{1,80}\]\s*\?[:?]\s*)?+(\\?+['"])(?!\1|password_here\1)[^\r\n]|(?:SECURE_)?AUTH_KEY\\?['"]\s*,\s*+(\\?+['"])(?!put your unique phrase)(?:(?!\2)[^\r\n\\]){20})/,
             WP_CONFIG, Store::Severity::High},
            # Spring Boot Actuator /env: the response envelope is distinctive.
            {/"propertySources"\s*:\s*\[/,
             ACTUATOR_ENV, Store::Severity::Medium},
            # The same from Boot 1, and /configprops, whose beans each carry their prefix.
            {/\A\s*+\{\s*"profiles"\s*:\s*\[[^\]]{0,400}\]\s*,\s*"server\.ports"\s*:/,
             ACTUATOR_ENV, Store::Severity::Medium},
            {/\A\s*+\{\s*"contexts"\s*:\s*\{[^{}]{1,200}\{\s*"beans"\s*:\s*\{[^{}]{1,300}\{\s*"prefix"\s*:\s*"[^"]{1,200}"\s*,\s*"properties"\s*:/,
             "Spring actuator configprops", Store::Severity::Medium},
          ].map { |(pattern, label, severity)| {Utf8.tolerant(pattern), label, severity} }
        end

        # Files that are found by name rather than served by a framework: what Discover, a wordlist or a
        # directory index turns up. {pattern, a second one the text must match too, label, severity}.
        # They are apart from `signatures`, whose labels `Active::ExposedFiles` asks for by path. Each
        # opens at the first byte or on a literal, so an ordinary body fails at once.
        #
        # These are also ordinary content of a code host, and a user's own upload on a file API, so
        # both are left out in `check_files`.
        class_getter files : Array({Regex, Regex?, String, Store::Severity}) do
          [
            # The banner each dump tool writes, after its own comments.
            {/\A\x{FEFF}?\s*+(?:(?:--[^\n]*+|\/\*[^\n]{0,200}\*\/;?)?[ \t\r]*+\n){0,8}?(?:-- (?:(?:MySQL|MariaDB) dump \d|PostgreSQL database (?:cluster )?dump|phpMyAdmin SQL Dump|Dumped from database version|HeidiSQL Version|Adminer [\d.]+ )|PRAGMA foreign_keys=OFF;\s*BEGIN TRANSACTION;)/,
             nil, "SQL dump", Store::Severity::High},
            # A GeoPackage is a map, and says so in its header.
            {/\ASQLite format 3\x00(?![\s\S]{40,60}GPKG)/, nil, "SQLite database", Store::Severity::Medium},
            {/\A\s*+\{\s*"version"\s*:\s*\d\s*,\s*"terraform_version"\s*:\s*"/, nil, "Terraform state", Store::Severity::High},
            # From its first key: a page that explains one quotes it further down. Skaffold and other tools have
            # a `kind: Config` under an `apiVersion` of their own.
            {/\A(?=(?:(?:[ \t]*+(?:#[^\n]*+)?|---)\r?\n)*+(?:apiVersion:[ \t]*["']?v1["']?[ \t]*\r?$|(?:clusters|contexts|current-context|kind|preferences|users):))[\s\S]*?^kind:[ \t]*["']?Config["']?[ \t]*\r?$/m,
             /^[ \t]*(?:- )?(?:client-key-data|token|password|id-token|refresh-token):[ \t]*["']?(?!#{SLOT}|REDACTED|DATA\+OMITTED)[^\s"'#]{8}/m,
             "kubeconfig", Store::Severity::High},
            # Written by `aws configure`. AWS's own example key ends in `EXAMPLEKEY`.
            {/^aws_secret_access_key[ \t]*=[ \t]*(?![A-Za-z0-9+\/]{30}EXAMPLEKEY|[Xx]{10})[A-Za-z0-9+\/]{40}[ \t]*\r?$/m, /\A\x{FEFF}?(?:[ \t]*+(?:[#;][^\n]*+)?+\r?\n)*+[ \t]*+\[[\w .\-]{1,64}\]/,
             "AWS credentials file", Store::Severity::High},
            {/^[ \t]*\/\/[\w.\-]+(?::\d+)?\/[^\s=:]*:_(?:authToken|auth|password)[ \t]*=[ \t]*["']?(?!#{SLOT}|\$[A-Z]|npm_[Xx]{4})[^\s"'#]{8}/m, /\A\x{FEFF}?(?:[ \t]*+(?:[#;][^\n]*+)?+\r?\n)*+[ \t]*+(?:\/\/[\w.\-]+|@?[\w\-]+(?::[\w\-]+)?)[^\n=]{0,200}=/,
             ".npmrc credentials", Store::Severity::High},
            {/\A\s*+\{\s*"auths"\s*:\s*\{\s*"[^"]{1,253}"\s*:\s*\{[^{}]{0,2000}?"(?:auth|password|identitytoken)"\s*:\s*"[^"<$]{8}/,
             nil, "Docker registry credentials", Store::Severity::High},
            {/\A(?:\s*+(?:#[^\n]*+)?\n)*+\s*+machine\s+[\w.\-]+\s+login\s+\S+\s+password\s+(?!#{SLOT})\S{4}/, nil, ".netrc credentials", Store::Severity::High},
            # The settings of a Spring or a Rails application, with a password that is a value (`secret_value`), and not
            # the words of a sample (`password1`, `changeit123`) or what is encrypted, kept elsewhere or filled in later. Under a `body: |` stands somebody's article.
            {/\A(?![\s\S]{0,8000}?^[\w\-]{1,60}:[ \t]*[|>][+\-\d]{0,2}[ \t]*\r?$)\x{FEFF}?(?:(?:[ \t]*+(?:#[^\n]*+)?|---[ \t]*+)\r?\n)*+[a-z][\w.\-]{0,60}:(?=\s)[\s\S]{0,8000}?^[ ]{2,4}(?:datasource:[ \t]*\r?$|adapter:[ \t]*["']?(?:postgres|mysql|sqlserver|oracle|trilogy))/m,
             /^[ ]{2,12}password:[ \t]*["']?(?!#{SLOT}|ENC\x28|\{cipher\}|vault:|arn:|\*\w|@[\w.\-]+@|%\w+%|__\w+__|(?i:changeit)|(?i:#{Secrets::README_PASSWORD})["']?[ \t]*(?:#|\r?$))(?=[^\s\d]*\d)[^\s"'#]{8,}["']?[ \t]*(?:#|\r?$)/m, "Spring or Rails settings with a password", Store::Severity::High},
            # The two files that say a whole repository can be read.
            {/\Aref: refs\/heads\/[\w.\/\-]{1,200}\s*\z/, nil, ".git/HEAD", Store::Severity::Medium},
            {/\ADIRC\x00\x00\x00[\x02-\x04]/, nil, ".git/index", Store::Severity::Medium},
            # The logs a framework writes under the web root, by the shape of the first line.
            {/\A\[\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d[^\]\n]{0,24}\] \w{1,32}\.(?:EMERGENCY|ALERT|CRITICAL|ERROR|WARNING|NOTICE|INFO|DEBUG): /, nil,
             "Laravel or Symfony log", Store::Severity::Medium},
            {/\A\[\d\d-[A-Z][a-z]{2}-\d{4} \d\d:\d\d:\d\d [A-Za-z\/_]{2,40}\] (?:PHP (?:Warning|Notice|Fatal error|Parse error|Deprecated|Stack trace|Strict Standards|Recoverable fatal error)|WordPress database error |Cron (?:un|re)schedule event error )/, nil,
             "PHP error log", Store::Severity::Medium},
            {/\A[DIWEF], \[\d{4}-\d\d-\d\dT[\d:.]{8,16} #\d+\]\s+(?:DEBUG|INFO|WARN|ERROR|FATAL) -- /, nil, "Rails log", Store::Severity::Medium},
            {/\A(?:\S{1,253} \S{1,64} \S{1,64} \[\d\d\/[A-Z][a-z]{2}\/\d{4}:\d\d:\d\d:\d\d [+\-]\d{4}\] "[^\n]{0,8000}\n){2}/, nil, "web server access log", Store::Severity::Medium},
            {/\A(?:\d{4}\/\d\d\/\d\d \d\d:\d\d:\d\d \[\w{4,6}\] \d+#\d+: |\[[A-Z][a-z]{2} [A-Z][a-z]{2} \d\d [\d:.]{8,15} \d{4}\] \[[\w:]{2,40}\] (?:\[pid \d+|\[client ))/, nil,
             "web server error log", Store::Severity::Medium},
          ].map { |(pattern, also, label, severity)| {Utf8.tolerant(pattern), Utf8.tolerant(also), label, severity} }
        end

        # A `.env` file is the one artifact with no structural envelope — it is just
        # `KEY=value` lines, which is also what a great many ordinary text responses look like.
        # So it is keyed on a SECRET-BEARING key at the start of a line, and gated separately
        # on the response NOT being a document (below): an HTML page listing these key names is
        # a deployment guide, whereas a text/plain body that opens a line with `DB_PASSWORD=`
        # and a non-empty value is the file itself.
        # No literal prefilter here on purpose: every candidate literal (`=`, `_`) is in
        # essentially every response body, so one would cost a full byte scan and reject
        # nothing. The content-type gate below is the real filter, and after it PCRE's own
        # first-byte set (the key initials following a newline) does the skipping.
        #
        # The value is read on the key's OWN line and must be one: `\s` crossed the newline, so an
        # empty `APP_KEY=` matched on the next line. Empty, `null`, an empty quoted string and a
        # trailing comment are what a stock `.env.example` ships (Laravel's has all but the last).
        # `^` under `/m` for the reason `.htpasswd` has it (27.1µs to 4.3µs over 18 KB).
        class_getter dotenv : Regex { Utf8.tolerant(/^(?:export[ \t]+)?(?:DB_PASS(?=[ \t]*=[ \t]*+(?:"[^"\r\n]*+"|'[^'\r\n]*+'|[^\s"'#]++)[ \t]*+(?:#|\r?$))|DB_PASSWORD|DATABASE_URL|APP_KEY|APP_SECRET|SECRET_KEY|SECRET_KEY_BASE|AWS_SECRET_ACCESS_KEY|STRIPE_SECRET_KEY|JWT_SECRET|MAIL_PASSWORD|REDIS_PASSWORD|POSTGRES_PASSWORD|MYSQL_PASSWORD|MYSQL_ROOT_PASSWORD|MONGO_URI|MONGODB_URI|NEXTAUTH_SECRET|AUTH_SECRET|SESSION_SECRET|DJANGO_SECRET_KEY|EMAIL_HOST_PASSWORD|SMTP_PASSWORD|OPENAI_API_KEY|ANTHROPIC_API_KEY)[ \t]*=[ \t]*(?!(?:null|""|'')[ \t]*(?:[\r\n#]|\z))(?!["']?(?:#{SLOT}))[^\s#]/m) }

        # A value that is a slot for one: a shell or template expression, or a placeholder.
        # `my-secret-pw` and `<b0gus` are passwords people do set.
        SLOT = %q(\$[\x28{]|\{\{|<[^<>\r\n]{1,80}>|%[\x28{]|(?i:change[_\-]?me|your(?:[_\-]|(?:pass(?:word)?|pwd?|secret|key|token)(?:here)?\b)|x{3,}(?![^\s"'\-x])|replace[_\-]|\*{3}))

        # What a `.env` opens with: an assignment, after blank lines, comments and the `[section]` of
        # the same keys in an ini file. A Markdown page, an
        # `llms.txt`, a React Server Components payload or an install script that quotes one opens
        # with its own text. Possessive, so a long run of comments is walked once.
        class_getter dotenv_open : Regex { Utf8.tolerant(/\A\x{FEFF}?(?:[ \t]*+(?:(?:[#;]|\/\/)[^\n]*+|\[[\w .\-]++\][ \t]*+)?+\r?\n)*+[ \t]*+(?:export[ \t]+)?[A-Za-z_][\w.\-]*[ \t]*=/) }

        # A line of a `.env`: `KEY=value` with an optional `export`.
        class_getter env_line : Regex { /\A(?:export\s+)?([A-Z][A-Z0-9_.\-]*)\s*=\s*(.*)\z/i }
        class_getter env_secret : Regex { /SECRET|PASSWORD|PASSWD|_PASS\z|_PWD\z|TOKEN|_KEY\z|_URI\z|DATABASE_URL|_DSN\z/i }
        # `REDIS_URL=redis://:p4ss@cache:6379`, under whatever name.
        class_getter url_password : Regex { /\A[a-z][a-z0-9+.\-]*:\/\/[^\s\/:@]*:[^\s\/@]+@/i }

        # The structure alone: at least two assignments, nothing that is not one, and one of them a
        # secret that has a value. `Active::ExposedFiles`, whose body answered to `/.env` itself,
        # needs no more.
        def self.dotenv_lines?(text : String) : Bool
          secret_line?(text) { |key, value| (env_secret.matches?(key) || url_password.matches?(value)) && !value.empty? && value != "null" && !value.starts_with?('#') }
        end

        # The same for a body nobody asked for by that name. It must open as one does, name the
        # secret as an environment variable or a Spring property, and give it a value with a digit
        # and no space: a language file is `KEY=value` lines too, and its `LOGIN_PASSWORD` is a label.
        def self.dotenv_shape?(text : String) : Bool
          return false unless dotenv_open.matches?(text) && dotenv_secret.matches?(text)
          secret_line?(text) { |key, value| secret_key.matches?(key) && secret_value.matches?(value) }
        end

        class_getter secret_key : Regex { /\A(?!NEXT_PUBLIC_|NUXT_PUBLIC_|EXPO_PUBLIC_|PUBLIC_|VITE_|REACT_APP_|GATSBY_)(?:[A-Z][A-Z0-9_]*(?:SECRET|PASSWORD|PASSWD|PASS|PWD|TOKEN|_KEY|SECRET_KEY_ID)|SECRET|PASSWORD|spring\.[\w.\-]*(?:password|secret))\z/ }
        class_getter secret_value : Regex { /\A(?!#{SLOT})(?=[^\s\d]*\d)[^\s"']{8,}\z/ }
        class_getter dotenv_secret : Regex { Utf8.tolerant(/(?:SECRET|PASSWORD|PASSWD|PASS|PWD|TOKEN|_KEY|password|secret)[ \t]*=[ \t]*["']?[^\s"'#]/) }

        # Every line is an assignment, a comment or an ini section, there are two of the first, and
        # the block accepts one of them. A quoted value may run over lines (a PEM key).
        private def self.secret_line?(text : String, & : String, String -> Bool) : Bool
          lines = assignment_lines(text)
          return false if lines.size < 2
          secret = false
          quote = nil
          lines.each do |line|
            if quote
              quote = nil if line.ends_with?(quote)
              next
            end
            m = env_line.match(line) || return false
            quote = m[2][0]?.try { |c| c if c.in?('"', '\'') && m[2].count(c) == 1 }
            secret ||= yield m[1], m[2].strip(%q('" ))
          end
          secret
        end

        private def self.assignment_lines(text : String) : Array(String)
          lines = text.lines.map(&.strip).reject { |l| l.empty? || l.starts_with?('#') || l.starts_with?(';') || l.starts_with?("//") || ini_section.matches?(l) }
          # The scan prefix may have cut the last line.
          lines.pop if lines.size > 2 && text.bytesize >= SCAN_PREFIX
          lines
        end

        class_getter ini_section : Regex { /\A\[[\w .\-]+\]\z/ }

        # Every artifact here DECLARES ITSELF in its opening bytes: `[core]` opens a git config,
        # `<title>phpinfo()</title>` is in the document head, an `.htpasswd` record is line one,
        # the actuator envelope keys are the outermost JSON object, and a `.env`'s keys sit at
        # the top. So the scan is bounded to this prefix instead of the full 64 KiB `body_text`.
        #
        # This is a real cost, not a hypothetical one: the rule runs on EVERY texty 2xx response,
        # so scanning the full 64 KiB `body_text` cost ~0.4ms per flow on the shared passive
        # fiber (measured, bench/probe_passive_bench) — for bytes that structurally cannot hold
        # the signal. A body already under the bound is used as-is and copies nothing.
        SCAN_PREFIX = 16 * 1024

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          # Only a SERVED artifact counts. A 403/404 error page can echo the requested path
          # (".../.git/config") and a redirect body carries nothing — same gate as
          # directory_listing, and for the same reason.
          return unless (200..299).includes?(resp.status)
          full = ctx.body_text
          return if full.nil? || full.empty?

          # A page of markup is not one of these files, it quotes one (a post about exposed `.git`
          # directories, WordPress or Spring docs). phpinfo() is the one that IS a page, and an
          # include can put wp-config.php into one: raw, where a page that quotes it writes
          # `&lt;?php`. So does a post served as JSON or Markdown, or it quotes the one line.
          markup = markup?(full)
          head = nil.as(String?)
          ExposedConfig.signatures.each do |(pattern, label, severity)|
            next if (markup && !label.in?(PHPINFO, WP_CONFIG)) || !ctx.sieve.may?(pattern)
            head ||= head_of(full)
            report(ctx, acc, label, severity) if signed?(head, pattern, label, markup)
          end
          return if markup
          check_dotenv(ctx, acc, head || full)
          check_files(ctx, acc, head || full, resp)
        end

        private def signed?(text : String, pattern : Regex, label : String, markup : Bool) : Bool
          return false unless pattern.matches?(text)
          label != WP_CONFIG || (markup ? ExposedConfig.raw_php : ExposedConfig.php_open).matches?(text)
        end

        private def check_files(ctx : Context, acc : Array(Detection), full : String, resp : Proxy::Codec::RawResponse) : Nil
          return if ctx.html? || ctx.js? || ctx.ct_low.try(&.includes?("markdown"))
          text = nil.as(String?)
          found = ExposedConfig.files.find do |(rx, also, _, _)|
            next unless ctx.sieve.may?(rx)
            head = text ||= head_of(full)
            rx.matches?(head) && (also.nil? || also.matches?(head))
          end
          return unless found
          _, _, label, severity = found
          return if OpsEndpoint.user_file?(resp.headers)
          report(ctx, acc, label, severity)
        end

        # `.env` is checked only for a NON-document response. An HTML page that lists
        # `DB_PASSWORD=…` is documentation (a README render, a deployment guide, a paste site);
        # the file served raw is text/plain, octet-stream, or type-less. One that a script includes and
        # sends as a page (`download.php?file=../.env`) has no tag in front, which `check` asks first, and
        # must be nothing but assignments.
        private def check_dotenv(ctx : Context, acc : Array(Detection), full : String) : Nil
          return if ctx.js? || ctx.ct_low.try(&.includes?("markdown")) || !ExposedConfig.dotenv_open.matches?(full)
          text = head_of(full)
          return if ctx.html? && !ExposedConfig.dotenv_lines?(text)
          # The example that a repository ships has `secret` and `root` for values.
          known = !ExposedConfig.example_path.matches?(Utf8.subject(ctx.req.target)) && ExposedConfig.dotenv.matches?(text)
          return unless known || ExposedConfig.dotenv_shape?(text) || named_dotenv?(ctx, text)
          report(ctx, acc, ".env file", Store::Severity::High)
        end

        # Asked for by its name (`/.env~`, `/download?file=../.env`), it needs no more than an account in it, or a secret of any shape.
        private def named_dotenv?(ctx : Context, text : String) : Bool
          path = Utf8.subject(ctx.req.target)
          return false unless ExposedConfig.dotenv_path.matches?(path) && !ExposedConfig.example_path.matches?(path)
          ExposedConfig.account.matches?(text) || ExposedConfig.dotenv_lines?(text)
        end

        class_getter dotenv_path : Regex { /(?:[\/=\\]|%2f|%5c)[\w\-]{0,20}\.env(?:[.~_\-][\w.\-]*)?(?=[?&;#%]|\z)/i }
        class_getter account : Regex { Utf8.tolerant(/^(?:export[ \t]+)?(?:DB_USERNAME|DB_USER|AWS_ACCESS_KEY_ID)[ \t]*=[ \t]*["']?[^\s"'#]/m) }
        class_getter example_path : Regex { /[.\-_](?:example|sample|dist|template|tpl|default)(?:\.\w{1,4})?(?:[?&]|\z)/i }
        class_getter raw_php : Regex { Utf8.tolerant(/<\?php\b/) }
        # In a JSON file API too, whose writer may escape the bracket (Go's and .NET's do), and in short.
        class_getter php_open : Regex { Utf8.tolerant(/(?:<|\\u003[Cc])\?(?:php\b|\s|\\[nr])/) }

        # The first byte that is not blank opens a tag, a `<?php` file's aside.
        private def markup?(text : String) : Bool
          bytes = text.to_slice
          i = bytes.index { |b| b > 0x20 }
          !i.nil? && bytes[i] == '<'.ord && bytes[i + 1]? != '?'.ord
        end

        # The first SCAN_PREFIX bytes, repaired. The cut can land mid-codepoint, and PCRE RAISES
        # on invalid UTF-8 rather than failing to match — `Passive.analyze` rescues per rule, so
        # that would not lose the flow's other findings, but it would silently cost this rule
        # every finding on every large page carrying any non-ASCII byte. So the slice is
        # validated before any pattern sees it.
        #
        # Through `Utf8.text`, not a bare `scrub`: the source is `body_text`, which is already
        # valid, so the ONLY way this slice can be broken is a cut landing mid-codepoint — i.e.
        # essentially never, while the scrub walked all 16 KiB a character at a time to find that
        # out. That mattered most on a body this rule cannot possibly hit: an image response's
        # `body_text` is a binary BODY_CAP prefix already expanded to U+FFFD, and this one call
        # was 139µs of the 625µs that response cost the passive fiber. Same repair either way.
        private def head_of(text : String) : String
          return text if text.bytesize <= SCAN_PREFIX
          Utf8.text(text.to_slice[0, SCAN_PREFIX])
        end

        # One code for the whole family: these are the same finding ("a server-side artifact is
        # readable") and an operator acts on them together, so they group and are dismissed
        # together. The artifact NAME rides in `evidence`, which accumulates per host (see
        # Store::ACCUMULATING_EVIDENCE_CODES), so a host serving both a .env and a phpinfo page
        # names both rather than pinning to whichever was captured first. The title is FIXED so
        # the severity-driven title adoption in upsert_probe_issue has nothing to swap.
        # What a repository shows is its own content, not the configuration of a server.
        private def report(ctx : Context, acc : Array(Detection), label : String, severity : Store::Severity) : Nil
          return if OpsEndpoint.code_host?(ctx.host)
          acc << Detection.new("exposed_config", Category::INFOLEAK, ctx.host, ctx.url,
            "Server configuration or diagnostic file exposed", severity, label, ctx.fid)
        end
      end
    end
  end
end
