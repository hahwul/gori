require "../../utf8"
require "./text_sieve"

module Gori
  module Probe
    module Passive
      # High-confidence credential shapes shared by body and WebSocket payload rules.
      # Evidence is always the credential TYPE label — NEVER the matched value.
      # {pattern, label}.
      #
      # Membership here means one thing: seeing this shape in a client-visible payload is a real
      # disclosure, because the shape is NEVER legitimately handed to a browser. That is what
      # earns the High severity. A shape an app routinely and correctly ships to its own client
      # does not belong in this list however secret-looking it is — see JWT below.
      module Secrets
        PLACEHOLDER_VALUES = Set{"true", "false", "0", "1", "on", "off", "yes", "no", "null", "undefined"}

        AWS_KEY_ID = "AWS access key id"

        # What separates the lines of a PEM block in a served page (see "private key block" below).
        PEM_BREAK = %q((?:[\s"'`+,]|\\+[nr]|<br ?/?>|&#1[03];)++)

        # A password made of the words of a README and a number, `mysecretpassword1`.
        README_PASSWORD = %q((?:password|passwd|pass|p4ssw0rd|passw0rd|secret|secure|strong|username|user|database|db|root|admin|super|your|my|the|app|some|random|test|example|here|redacted|postgres|mysql|mongo|[_\-])++\d{0,4})

        # From a database URI's `://` to its `@`. Every match of that pattern holds one, and unlike
        # the scheme alternation in front it opens on a literal, so it is the pattern's prefilter.
        #
        # The password is no slot for one (`<password>`, `#{password}`, `$db_password`, `%PASSWORD%`),
        # nor MongoDB's example. On a host with no dot, which is a compose file's, it is not made of
        # the words a README writes there either (`mysecretpassword`, `password123`).
        DB_USERINFO = %q(:\\?\/\\?\/[^\s:@\/]{0,64}:(?!(?i:(?:my|your)?[_\-]?pass(?:word|wd)?@|changeme@|secret@|yourpass|&lt;|%3C|README_PASSWORD@(?![\w\-]+\.))|[<{\[•]|[#]\{|\$[{\x28]|%\x28|%[A-Z_]+%@|\$(?:[A-Z_]+|\w*(?:[Pp]ass|[Pp]wd|[Ss]ecret|[Cc]red)\w*)@|\*{3}|\d{1,5};|D1fficultP%40ssw0rd@)[^\s:@\/]{8,}@).sub("README_PASSWORD", README_PASSWORD)

        # A vendor's own placeholder: the key format with its random part written as a run
        # (`hooks.slack.com/services/T00000000/B00000000/XXXXXXXX…`, `AKIAXXXXXXXXXXXXXXXX`,
        # `ghp_xxxx…`), which docs, input hints and translation bundles carry. Eight in a row is
        # out of reach for a random key.
        class_getter masked : Regex { Utf8.tolerant(/[xX]{8}|0{8}|\*{8}/) }

        # Does `text` hold a real match of one `patterns` entry, a placeholder not being one?
        def self.leaked?(pattern : Regex, prefilter : Regex?, text : String) : Bool
          return false unless (prefilter.nil? || prefilter.matches?(text)) && pattern.matches?(text)
          text.scan(pattern) { |m| return true unless placeholder?(m[0]) || typed_out?(m[0]) }
          false
        end

        # A vendor's prefix and a key somebody made up for a guide (`ghp_abc123def456ghi789…`, `hf_a1b2c3d4e5f6…`).
        # Not a part of `placeholder?`, which other rules ask about values of any kind. A password (`Abcd1234!`) is
        # often typed like that and real, so nothing is asked of an address or a tag that holds one.
        class_getter made_up : Regex { Utf8.tolerant(/(?i:abc123|abcd1234|1234abcd|deadbeef|qwertyui|abcdef12)|a1b2c3d4e5|A1B2C3D4E5/) }

        private def self.typed_out?(match : String) : Bool
          !match.includes?('@') && !match.includes?(';') && !match.starts_with?('-') && !match.starts_with?('<') &&
            !match.starts_with?("jdbc:") && made_up.matches?(match)
        end

        # Behind the last letter of an escape (`"key:\nghp_…"`, `\u003dAKIA…`, `%3Dsk_live_…`) no word starts, and
        # that is where a log or a URL inside of JSON has its keys. Only asked of a text that has the prefix.
        ESCAPE = %q((?<=\\[nrtbf]|\\u00[0-9A-Fa-f]{2}|\\x[0-9A-Fa-f]{2}|%[0-9A-F]{2}|\[\dm|\[\d\dm|\[\d;\d\dm))
        # The pattern where any letter may stand in front, and where an escape must.
        @@behind_escape = Hash(Regex, {Regex, Regex}?).new.compare_by_identity

        # `leaked?` of a body, where a key may stand behind such an escape too. Whichever it is, it matches with any
        # letter in front: nearly every body is done after that one question.
        def self.disclosed?(pattern : Regex, prefilter : Regex?, text : String) : Bool
          behind = @@behind_escape.fetch(pattern) do
            bare = pattern.source.lchop?("\\b")
            @@behind_escape[pattern] = bare ? {Regex.new(bare, pattern.options), Regex.new(ESCAPE + bare, pattern.options)} : nil
          end
          return leaked?(pattern, prefilter, text) if behind.nil?
          # A gate that asks for the start of a word itself says nothing about a key behind an escape.
          gated = prefilter.nil? || prefilter.matches?(text)
          return false unless (gated || prefilter.try(&.source.starts_with?("\\b"))) && behind[0].matches?(text)
          (gated && leaked?(pattern, nil, text)) || leaked?(behind[1], nil, text)
        end

        # The same written another way: the digits, the alphabet, one letter over and over, or words
        # (`sk_live_yourSecretKeyHere`, `ghp_1234567890abcdefghij…`). One random key in 100,000 holds
        # one of these.
        class_getter sample : Regex { Utf8.tolerant(/([A-Za-z0-9])\1{7}|12345678|(?i:abcdefgh)|[Yy]our|YOUR|(?i:example|placeholder|replace|redacted)/) }

        # Asked of a vendor's key only: a database password may be `12345678` and its host
        # `db.example-app.io`, and those match with the `@` or the `;` between them, a PEM block with
        # its dashes.
        def self.placeholder?(match : String) : Bool
          return true if masked.matches?(match)
          return jdbc_sample?(match) if match.starts_with?("jdbc:")
          !match.includes?('@') && !match.includes?(';') && !match.starts_with?('-') && sample.matches?(match)
        end

        # A README's, by its host or its password, and `user=postgres&password=postgres` or its words on a
        # host with no dot, as in a URI.
        private def self.jdbc_sample?(match : String) : Bool
          host = match[jdbc_host, 1]? || return false
          password = match.rpartition("assword=")[2]
          return true if sample_host.matches?(host) || sample_password.matches?(password)
          !host.includes?('.') && (password == match[jdbc_user, 1]? || readme_password.matches?(password))
        end

        class_getter jdbc_host : Regex { /\Ajdbc:[a-z0-9:]{3,30}:\\?\/\\?\/([^\s:\/\\?;,]{1,200})/ }
        class_getter jdbc_user : Regex { /[?&;][Uu]ser(?:[Nn]ame)?=([^&;]{1,128})/ }
        class_getter sample_host : Regex { /(?:\A|[.\-])(?:(?:your|my)(?:[\-_.]|host|server|db|database|domain|company)|example\.(?:com|org|net)\z)|\A(?:host|hostname|server|servername|address)\z/i }
        class_getter sample_password : Regex { /([A-Za-z0-9])\1{7}|[Yy]our|YOUR|(?i:example|placeholder|replace|redacted)/ }
        class_getter readme_password : Regex { /\A(?i:#{README_PASSWORD})\z/ }

        # The third field is an optional prefilter, true of every text the pattern matches, and the last
        # is what `TextSieve` asks of one. A caller reading a short value can ignore both.
        #
        # A .NET password always stands behind the `;` of the field in front of it, so its prefilter asks for
        # both: `password=` alone is in many a bundle, and the pattern costs a millisecond there.
        #
        # PCRE skips to a pattern's first two bytes, so a pattern whose prefix opens on a pair every
        # script is full of (`li`, `np`, `gl`) opens on the rarer end of that prefix instead and looks
        # back for the rest: 20µs a megabyte against 60 to 120.
        class_getter patterns : Array({Regex, String, Regex?, TextSieve::Needs}) do
          password = /ssword(?<=;[Pp]assword|;\s[Pp]assword)\s?=/
          pwd = /(?i:wd)(?<=;PWD|;[Pp]wd|;\sPWD|;\s[Pp]wd)\s?=/
          ([
            # The key ids AWS publishes as documentation placeholders all end in `EXAMPLE`
            # (`AKIAIOSFODNN7EXAMPLE` in the SigV4 signing example, `AKIAI44QH8DHBEXAMPLE` in the IAM
            # guide, a dozen more across the service guides); a page reproducing one is documenting
            # AWS, not leaking a key. One real id in 36^7 ends so. The example SECRET beside them
            # (`wJalrXUtnFEMI/…EXAMPLEKEY`) is a shapeless 40-char blob that no pattern here ever
            # matched.
            #
            # Nor does a SIGNATURE that names its key: a presigned S3 URL or an upload form carries
            # the id so the bucket can look the key up, and the secret never leaves the server. That
            # is the id followed by its SigV4 scope (`/20260101/us-east-1/…`, however the page
            # escapes the slash), or the SigV2 query parameter. `AWSAccessKeyId=` at the start of a
            # line is the downloaded `rootkey.csv`, so only the one inside a query is screened. A
            # SigV2 upload form names it in a field instead, next to the `policy` it signed, in the
            # page or in the JSON the page builds the form from; one with the secret beside it is no form.
            # A session token between the two may be longer than what is looked through. S3 repeats the id of
            # a signature it does not take in an element of its error, in front of what it made of the request.
            {/\b(?:AKIA|ASIA)(?![0-9A-Z]{9}EXAMPLE\b)[0-9A-Z]{16}\b
              (?!(?:\\?\/|%(?:25)?2[Ff]|\\u002[Ff]|&[#]x2[Ff];|&[#]47;)\d{8}(?!\d))
              (?<![?&;]AWSAccessKeyId=.{20})(?<!u0026AWSAccessKeyId=.{20})
              (?<!AWSAccessKeyId%3[Dd].{20}|AWSAccessKeyId%253[Dd].{20}|AWSAccessKeyId\\u003[dDeE].{20}|AWSAccessKeyId\\x3[dDeE].{20})
              (?!(?<=<AWSAccessKeyId>.{20})<\/AWSAccessKeyId>\s*+<(?:\/Error|StringToSign|CanonicalRequest|SignatureProvided|RequestId|HostId|Resource)\b)
              (?!(?<=AWSAccessKeyId":".{20}|AWSAccessKeyId":[ ]".{20}|AWSAccessKeyId"[ ]value=".{20})["'](?![^{}]{0,1024}?[Ss]ecret)(?:[^{}]{0,1024}?["'][Pp]olicy["']|,?[^{}"']{0,40}["'][Xx]-[Aa]mz-[Ss]ecurity-[Tt]oken["']))/x, AWS_KEY_ID},
            # GitHub's documentation prints one token under every prefix. Each prefix is written out, here and
            # below: in a class or cut off after three letters it is no literal of four for `TextSieve`.
            {/\b(?:ghp_|gho_|ghu_|ghs_|ghr_)(?!16C7e42F292c6912E7)(?:[0-9A-Za-z]{36}|(?<=ghr_)[0-9A-Za-z]{76})\b/, "GitHub token"},
            {/\bgithub_pat_[0-9A-Za-z_]{22,}\b/, "GitHub fine-grained token"},
            # GitLab's stable rules cover classic and routable PATs, with an optional version field on routable tokens.
            {/pat-(?<=\bglpat-)(?:[0-9A-Za-z_\-]{20}|[0-9A-Za-z_\-]{27,300}\.(?:[0-9a-z]{2}\.)?[0-9a-z]{9})(?![0-9A-Za-z_\-])/, "GitLab token"},
            {/tt-(?<=\bglptt-)(?:[0-9A-Za-z_\-]{20}|[0-9A-Za-z_\-]{40})(?![0-9A-Za-z_\-])/, "GitLab pipeline trigger token"},
            # The other tokens GitLab issues to a machine, in the lengths its own secret detection rules
            # give (a routable one ends in `.01.` and nine more). A random one has a digit or a capital
            # early, a CSS class has none. The feed, incoming mail and feature flag tokens (`glft-`,
            # `glimt-`, `glffct-`) are left out: GitLab prints the first two in its own pages, and the
            # last goes to clients.
            {/\b(?=gl[a-z]{2,5}-[a-z_\-]{0,19}[0-9A-Z])(?:(?:glrt-|glrtr-|glrct-|gldt-)(?:(?:t\d_)?[0-9A-Za-z_\-]{20}|[0-9A-Za-z_\-]{23,300}+\.(?:[0-9a-z]{2}\.)?[0-9a-z]{9})|glsoat-[0-9A-Za-z_\-]{20}|glagent-(?:[0-9A-Za-z_\-]{50}|[0-9A-Za-z_\-]{27,300}+\.(?:[0-9a-z]{2}\.)?[0-9a-z]{9})|gloas-[0-9A-Za-z_\-]{64})(?![0-9A-Za-z_\-])/, "GitLab runner, deploy, agent, SCIM or app token"},
            # Every issued Slack token carries numeric team/user/bot id segments, so a body with no
            # digit at all is the docs placeholder (`xoxb-your-bot-token`, `xoxb-xxxxxxxx-xxxx`).
            # The lookahead is BOUNDED (≤32, no digits in its own class): an unbounded `[0-9A-Za-z\-]*\d`
            # rescans the whole run from every `\b` start on a digit-less body, which is quadratic — a
            # `"xoxb-"`-repeat body stalled the passive fiber for seconds (#review). A real token carries
            # a numeric team/user id within its first bytes.
            {/\b(?:xoxb|xoxa|xoxp|xoxr|xoxs)-(?=[A-Za-z\-]{0,32}\d)[0-9A-Za-z\-]{10,}/, "Slack token"},
            # Stripe LIVE keys only (test keys aren't sensitive); the prefix is distinctive.
            {/\b(?:sk|rk)_live_[0-9A-Za-z]{20,}\b/, "Stripe secret key"},
            {/\bSG\.[\w\-]{22}\.[\w\-]{43}(?![\w\-])/, "SendGrid API key"},
            {/m_(?<=\bnpm_)[0-9A-Za-z]{36}\b/, "npm access token"},
            # The header alone is not a key: crypto libraries carry it to parse or build a PEM, and
            # docs print it around a placeholder. So key material must follow, 40 base64 characters
            # where every real key's first line has 64. What may stand between is the line break as
            # served (raw, `\n` in a JSON or JS string, `<br>`, a quoted string per line) and the
            # RFC 1421 / OpenPGP header lines (`Proc-Type:`, `DEK-Info:`, `Version:`). JSON may
            # escape a `/` inside the key. The repeats are possessive, so a header followed by blank
            # space is walked once instead of being re-split in every way, and a header line ends at
            # the next BEGIN, or a run of them would be read from each to the end.
            {/-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY(?: BLOCK)?-----#{PEM_BREAK}(?:[A-Z][A-Za-z\-]{2,20}: (?:[^\r\n\\<\-]|-(?!----BEGIN ))*+#{PEM_BREAK})*+(?:[A-Za-z0-9+\/]|\\\/){40}/, "private key block"},
            # Client-side shapes — these routinely ship hard-coded in HTML/JS bundles, so each one
            # here has to clear the membership rule above on its own. Two shapes that used to sit
            # in this block did not, and were removed:
            #
            #   * a Google OAuth CLIENT ID (`<digits>-<32>.apps.googleusercontent.com`). It is
            #     public by construction — the browser carries it in the authorization URL of every
            #     Google Sign-In redirect, and Google documents it as non-secret. So this fired
            #     High on every site using Google Sign-In: the exact JWT failure described below,
            #     one tier up. Dropped rather than given its own Info code, because unlike a JWT it
            #     says nothing an analyst can act on beyond "this site uses Google Sign-In", which
            #     is a `tech` fingerprint's job. The CREDENTIAL half of that pair is the client
            #     secret, and it does have a shape — `GOCSPX-`, added below — so removing the id
            #     costs no coverage of the thing that actually matters.
            #   * a Mapbox PUBLIC token (`pk.`). Mapbox issues `pk.` precisely to be embedded in
            #     client-side JS and it can only carry public scopes; `sk.` is the secret half.
            #     Restricted to `sk\.` below, so a site simply drawing a map is no longer a High.
            #
            # (Removing the Google client id also took the single most expensive pattern out of
            # this loop: `\b\d{6,}` anchors PCRE on "a digit", so in a minified bundle it retried
            # at every digit run — 549µs of the ~1.3ms `body_leaks` spent per texty flow.)
            {/\bsk\.eyJ[\w\-]{20,}\.[\w\-]{20,}\b/, "Mapbox secret token"},
            # The Google OAuth CLIENT SECRET — the half of the pair that IS a credential, and the
            # one the removed client-id pattern was quietly standing in for. Google has issued
            # these as `GOCSPX-` + 28 chars since 2021, so it is prefix-anchored and high-
            # confidence like the rest of this list, and a server has no business emitting one.
            {/\bGOCSPX-[A-Za-z0-9_\-]{28}\b/, "Google OAuth client secret"},
            {/\bhttps:\\?\/\\?\/hooks\.slack\.com\\?\/(?:services\\?\/T[0-9A-Za-z]+\\?\/B[0-9A-Za-z]+|workflows\\?\/T[0-9A-Z]+\\?\/A[0-9A-Z]+\\?\/\d+|triggers\\?\/[TE][0-9A-Z]+\\?\/\d+)\\?\/[0-9A-Za-z]{16,}/, "Slack webhook url"},
            {/\bSK[0-9a-f]{32}\b/, "Twilio api key"},
            # LLM provider keys. Both vendors' formats are prefix-anchored and long, so the
            # prefix alone is already the discriminator — the length floors just stop a prose
            # mention of the prefix ("keys start with sk-ant-") from matching.
            {/\bsk-ant-(?:api|admin|oat)\d{2}-[A-Za-z0-9_\-]{40,}/, "Anthropic API key"},
            {/\bsk-proj-[A-Za-z0-9_\-]{40,}/, "OpenAI project key"},
            # OpenAI's service-account and admin keys, and the older user key, whose middle is the
            # fixed `T3BlbkFJ`.
            {/\bsk-(?:(?:svcacct|admin)-[A-Za-z0-9_\-]{40,}|[A-Za-z0-9]{20}T3BlbkFJ[A-Za-z0-9]{20}\b)/, "OpenAI API key"},
            # Slack app-level token (`xapp-`), a shape the existing xox[baprs]- pattern does not
            # cover: different prefix, different body (version-counter, app id, 64 hex chars).
            {/\bxapp-\d-[A-Z0-9]+-\d+-[a-f0-9]{64}\b/, "Slack app-level token"},
            {/\b(?:shpat|shpss|shpca|shppa)_[0-9a-f]{32}\b/, "Shopify access token"},
            {/\b(?:sq0atp|sq0csp)-[A-Za-z0-9_\-]{20,}/, "Square access token"},
            # Telegram bot token: the `<numeric id>:AA…` shape is the distinctive part. Anchored on
            # its `:AA`, with the id looked back for: opening on `\d{8,10}` made every digit of a
            # minified bundle a start to try, which was most of this whole list's time. In the API's
            # own URL the id follows `bot`.
            {/:AA(?<=\b\d{8}:AA|\b\d{9}:AA|\b\d{10}:AA|\bbot\d{8}:AA|\bbot\d{9}:AA|\bbot\d{10}:AA)[A-Za-z0-9_\-]{32,35}\b/, "Telegram bot token"},
            {/\bpypi-AgEIcHlwaS5vcmc[A-Za-z0-9_\-]{50,}/, "PyPI API token"},
            # Hugging Face user/org access token (`hf_` + 34 alphanumerics) and DigitalOcean
            # personal / OAuth / refresh tokens (`dop_v1_` / `doo_v1_` / `dor_v1_` + 64 hex). Both
            # are fixed-length, so the trailing \b keeps a longer or shorter run from matching.
            {/\bhf_[A-Za-z0-9]{34}\b/, "Hugging Face token"},
            {/_v1_(?<=\bdo[opr]_v1_)[a-f0-9]{64}\b/, "DigitalOcean token"},
            # Azure Storage connection string — AccountKey is the credential; the surrounding
            # DefaultEndpointsProtocol/AccountName literals make it unmistakable.
            # .NET's JSON writers escape `+` and `=`. The storage and Cosmos emulators have one fixed
            # key each, which Microsoft publishes and its SDK carries.
            {/AccountKey(?:=|\\u003[Dd])(?!Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1|C2y6yDjf5\/R\+ob0N8A7Cgv30VRDJIWE)(?:[A-Za-z0-9+\/]|\\u002[Bb]|\\\/){86}(?:==|(?:\\u003[Dd]){2})/, "Azure Storage account key"},
            {/SharedAccessKey=[A-Za-z0-9+\/]{43}=(?![A-Za-z0-9+\/=])/, "Azure Service Bus key"},
            # Vendor keys with a prefix of their own and a fixed shape, none of them meant for a
            # page. A format with a weak prefix (`dapi`, `r8_`, `key-`) is left out.
            {/\bhvs\.(?:[A-Za-z0-9_\-]{90,120}|(?=[A-Za-z]{0,23}\d)[A-Za-z0-9]{24})(?![A-Za-z0-9_\-])/, "HashiCorp Vault token"},
            {/\bhvb\.[A-Za-z0-9_\-]{138,300}(?![A-Za-z0-9_\-])/, "HashiCorp Vault token"},
            {/\.atlasv1\.(?<=\b[A-Za-z0-9]{14}\.atlasv1\.)[A-Za-z0-9_\-=]{60,70}/, "Terraform Cloud token"},
            {/\bpat[A-Za-z0-9]{14}\.[0-9a-f]{64}\b/, "Airtable access token"},
            {/\bpat-(?:na|eu)\d-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/, "HubSpot access token"},
            {/tn_(?<=\bntn_)\d{11}[A-Za-z0-9]{35}\b/, "Notion token"},
            {/_api_(?<=\blin_api_)[A-Za-z0-9]{40}\b/, "Linear API key"},
            {/\bNRAK-[A-Z0-9]{27}\b/, "New Relic user key"},
            {/\bPMAK-[0-9a-f]{24}-[0-9a-f]{34}\b/, "Postman API key"},
            {/\bwhsec_[A-Za-z0-9+\/]{32,}/, "Stripe webhook secret"},
            {/sa_(?<=\bglsa_)[A-Za-z0-9]{32}_[0-9a-fA-F]{8}\b/, "Grafana service account token"},
            {/\bdckr_[po]at_[A-Za-z0-9_\-]{27,}/, "Docker Hub token"},
            {/\bATATT3xFfGF0[A-Za-z0-9_\-=]{60,}/, "Atlassian API token"},
            {/\bsb_secret_[A-Za-z0-9_\-]{22,}/, "Supabase secret key"},
            {/\bsbp_(?:oauth_)?[0-9a-f]{40}\b/, "Supabase access token"},
            {/\bgsk_[A-Za-z0-9]{52}\b/, "Groq API key"},
            {/\bsk-or-v1-[0-9a-f]{64}\b/, "OpenRouter API key"},
            {/\bxai-[A-Za-z0-9]{80}\b/, "xAI API key"},
            # The key that took over from `AIza…` for Gemini in 2026. It acts as a service account, and
            # Google says to keep it out of the page, so it is none of the public keys below.
            {/\bAQ\.Ab[A-Za-z0-9_\-]{48}(?![A-Za-z0-9_\-])/, "Google Gemini API key"},
            # A run of prefixes would be read again from each, so a key ends at the next one.
            {/\bnvapi-(?:[A-Za-z0-9_]|-(?<!nvapi-)){64}(?![A-Za-z0-9_\-])/, "NVIDIA API key"},
            {/\bpcsk_[A-Za-z0-9]{5,6}_[A-Za-z0-9]{63}\b/, "Pinecone API key"},
            {/v2_(?<=\blsv2_)(?:pt|sk)_[0-9a-f]{32}_[0-9a-f]{10}\b/, "LangSmith API key"},
            # A user's, an integration's or a service account's, and an organization's, which is a JSON
            # object and a secret in base64. The DSN a page carries is public.
            {/\bsntry(?:[uaim]_[0-9a-f]{64}\b|s_eyJ(?:[A-Za-z0-9+\/]|\\\/){40,500}+={0,2}_(?:[A-Za-z0-9+\/]|\\\/){43}(?![A-Za-z0-9+\/]))/, "Sentry auth token"},
            {/\bxkeysib-[0-9a-f]{64}-[A-Za-z0-9]{16}\b/, "Brevo API key"},
            # The keys Azure issues now carry a mark of Microsoft's own at a fixed place: those of its AI and
            # DevOps services, of a Function App and of a storage account.
            {/JQQJ99(?<=\b[A-Za-z0-9]{52}JQQJ99)[A-Za-z0-9]{26}\b/, "Azure API key"},
            {/AzFu(?<=(?<![\w\-])[\w\-]{44}AzFu)[\w\-]{5}[AQgw]==/, "Azure Functions key"},
            {/\+ASt(?<=(?<![A-Za-z0-9+\/])[A-Za-z0-9+\/]{76}\+ASt)[A-Za-z0-9+\/]{5}[AQgw]==/, "Azure Storage account key"},
            {/Q~(?<=(?<![\w~.\-])[\w~.]{3}\dQ~)[\w~.\-]{31,34}(?![\w~.\-])/, "Microsoft Entra client secret"},
            {/ABSK(?<=(?<![A-Za-z0-9+\/])ABSK)[A-Za-z0-9+\/]{109,269}+={0,2}+(?![A-Za-z0-9+\/=])/, "Amazon Bedrock API key"},
            {/\bv1\.0-[0-9a-f]{24}-[0-9a-f]{146}\b/, "Cloudflare origin CA key"},
            {/\b(?:cfut_|cfat_|cfk_)[A-Za-z0-9]{40,64}\b/, "Cloudflare API token"},
            {/\btskey-(?:auth|api|client|scim|webhook)-[A-Za-z0-9]{10,24}(?:CNTRL)?-[A-Za-z0-9]{20,40}\b/, "Tailscale key"},
            {/\b(?:fm2_|fm1a_|fm1r_)[A-Za-z0-9+\/]{100,}={0,3}/, "Fly.io access token"},
            {/\b(?:dp\.pt\.|dp\.ct\.|dp\.sa\.|dp\.scim\.|dp\.audit\.|dp\.st\.(?:[a-z0-9_\-]{2,35}\.)?)[A-Za-z0-9]{40,44}\b/, "Doppler token"},
            {/\bops_eyJ[A-Za-z0-9+\/]{250,}={0,3}/, "1Password service account token"},
            # But the key of its own README.
            {/\bAGE-SECRET-KEY-1(?!GQ9778VQXMMJVE8SK7J6)[QPZRY9X8GF2TVDW0S3JN54KHCE6MUA7L]{58}\b/, "age secret key"},
            {/tkn_(?<=\bpscale_tkn_)[\w=.\-]{32,64}|\bpscale_(?:pw|oauth)_[\w=.\-]{32,64}/, "PlanetScale token"},
            {/_sk_(?<=\bmdb_sa_sk_)[\w\-]{40}\b/, "MongoDB Atlas service account secret"},
            {/\bglc_eyJ[A-Za-z0-9+\/]{40,400}={0,3}/, "Grafana Cloud token"},
            {/\b(?:dt0c01\.|dt0s01\.)[A-Za-z0-9]{24}\.[A-Za-z0-9]{64}\b/, "Dynatrace token"},
            {/\bbkua_[0-9a-f]{40}\b/, "Buildkite token"},
            {/\bCCIPAT_[A-Za-z0-9]{22}_[0-9a-f]{40}\b/, "CircleCI token"},
            {/\bpul-[0-9a-f]{40}\b/, "Pulumi access token"},
            {/\brubygems_[0-9a-f]{48}\b/, "RubyGems API key"},
            {/\bAKCp[A-Za-z0-9]{69}\b/, "JFrog API key"},
            {/\b(?:squ_|sqa_|sqp_)[0-9a-f]{40}\b/, "SonarQube token"},
            {/\bfigd_[A-Za-z0-9_\-]{40}(?![A-Za-z0-9_\-])/, "Figma token"},
            {/\bCFPAT-[A-Za-z0-9_\-]{43}(?![A-Za-z0-9_\-])/, "Contentful management token"},
            {/\bvercel_blob_rw_[A-Za-z0-9]{16}_[A-Za-z0-9]{30,}\b/, "Vercel Blob token"},
            {/\bpplx-[A-Za-z0-9]{48}\b/, "Perplexity API key"},
            {/\btvly-(?:dev-|prod-)?[A-Za-z0-9]{32}\b/, "Tavily API key"},
            {/\be2b_[0-9a-f]{40}\b/, "E2B API key"},
            {/\bnapi_[a-z0-9]{64}\b/, "Neon API key"},
            {/\bnfp_[A-Za-z0-9]{36}\b/, "Netlify token"},
            {/\bEZAK[A-Za-z0-9]{54}\b/, "EasyPost API key"},
            {/\bFLWSECK-[0-9a-f]{32}-X\b/, "Flutterwave secret key"},
            # The live ones only. `live_ck_` and `live_gck_` are for the page.
            {/(?:_sk_|_gsk_)(?<=\blive_sk_|\blive_gsk_)[A-Za-z0-9]{24,40}\b/, "Toss Payments secret key"},
            {/\bpdl_live_apikey_[a-z0-9]{26}_[A-Za-z0-9]{22}_[A-Za-z0-9]{3}\b/, "Paddle API key"},
            # DeepSeek, Alibaba's Model Studio and the gateways that speak OpenAI's protocol. The prefix is that of
            # a file in Slovak too (`data/sk-<md5>.json`), so the key's name or `Bearer` has to stand in front, and for 32
            # hex digits no name that any list has (`"cacheKey"`, `key:` of a row). A guide's `curl -H "Authorization: Bearer
            # sk-…"` is no such string. The key is looked at first, which costs the least. One with `T3BlbkFJ` in it is OpenAI's own, above.
            {/sk-(?=[0-9a-f]{32}|[A-Za-z0-9]{48})(?<="Bearer sk-|'Bearer sk-|`Bearer sk-|#{behind_key("sk-")})(?:(?<="Bearer sk-|'Bearer sk-|`Bearer sk-|#{behind_key("sk-", API_KEY_NAMES)})[0-9a-f]{32}|(?![A-Za-z0-9]{20}T3BlbkFJ)(?=[a-zA-Z]*\d)(?=[a-z\d]*[A-Z])[A-Za-z0-9]{48})(?![\w\-.\/])/, "AI service API key"},
            {/\bsecret_[A-Za-z0-9]{43}\b/, "Notion token"},
            {/\bsk-lf-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/, "Langfuse secret key"},
            {/\b(?:#{hex_behind("sk_")})[0-9a-f]{47}\b/, "ElevenLabs API key"},
            {/\bphx_[A-Za-z0-9]{43,48}\b/, "PostHog personal API key"},
            {/\baccess_token\$production\$[0-9a-z]{16}\$[0-9a-f]{32}\b/, "Braintree access token"},
            # Not a file named by its hash (`/img/<md5>-us1.png`), nor the zeros and the digits of a guide.
            {/(?:-us1|-us2|-us3|-us4|-us5|-us6|-us7|-us8|-us9)(?<=(?<![\w\/.\-])[0-9a-f]{32}-us\d)(?<!0{8}-us\d|9abcdef-us\d)\d?(?![\w.\/\-])/, "Mailchimp API key"},
            {/\.webhook\.office\.com\\?\/webhookb2\\?\/[0-9a-f\-]{36}@[0-9a-f\-]{36}\\?\/IncomingWebhook\\?\/[0-9a-f]{32}/, "Microsoft Teams webhook url"},
            {/\bdiscord(?:app)?\.com\\?\/api\\?\/(?:v\d{1,2}\\?\/)?webhooks\\?\/\d{17,20}\\?\/[A-Za-z0-9_\-]{60,}/, "Discord webhook url", /webhooks\\?\/\d/},
            # A database/broker URI carrying inline credentials — the single most common shape a
            # leaked config file or a stack trace exposes. Guarded twice against the tutorial /
            # docs-page false positive that a bare `scheme://user:pass@host` would produce: the
            # password must be at least 8 characters (placeholder passwords in documentation are
            # `pass`, `pwd`, `secret`, `password`, `changeme`, all shorter or excluded below), and
            # the host must not be a loopback or a reserved example domain. Those two together are
            # what keep this out of the "every page that documents a connection string" trap.
            # The placeholder words match in any case (`USER:PASSWORD@`), and a templated password
            # (`<password>`, `${DB_PASSWORD}`, `{{ db_pass }}`, `$DB_PASS`, `****`) is a slot for
            # one, not a credential: config templates and compose files print exactly those.
            # The user may be empty (`redis://:password@host`, Redis's usual form), the scheme may
            # name a driver (SQLAlchemy's `postgresql+psycopg2`), and PHP's JSON escapes each `/`.
            # Nor is `postgres:postgres@db` one: the user's name again, on a host with no dot, is
            # the compose file every image's README prints. On a real host it stays reported, and so
            # is `root:rootpassword`. JDBC's `sqlserver://host:1433;user=a@b` has a port there.
            {/\b(?:postgres(?:ql)?|mysql|mariadb|mongodb|redis|rediss|amqps?|clickhouse|mssql|sqlserver)(?:\+[a-z0-9_]{1,20})?(?!:\\?\/\\?\/([^\s:@\/]{1,64}):\1@[\w\-]+(?![\w.\-]))#{DB_USERINFO}(?!localhost|127\.0\.0\.1|\[::1\]|(?:[\w\-]+\.){0,4}example\.(?:com|org|net|mongodb\.net)\b)[\w.\-]+/,
             "database URI with inline credentials", /#{DB_USERINFO}/},
            # And as JDBC does, with the password behind the address: `jdbc:postgresql://db1:5432/app?user=app&password=…`.
            {/\bjdbc:[a-z0-9:]{3,30}:\\?\/\\?\/(?!localhost|127\.)[^\s"'<>?;]{3,200}[?;](?:[^\s"'<>]{0,200}?[&;])?[Pp]assword=(?![xX]{4}|(?:\[[^\s"'<>&;]{0,60}\]|\([^\s"'<>&;]{0,60}\)|:\w{1,60}+|\.{3,60}+|(?i:(?:my|your|new|db|the|some)?[_\-]?(?:pass(?:word|wd)?|passw0rd|p4ssw0rd|secret|changeme|root|admin|test)))(?![^\s"'<>&;]))[^\s"'<>&;${}%*\\]{6,}/, "database URI with inline credentials", /\bjdbc:/},
            # The same as .NET writes it (`Server=db1;Database=app;User Id=sa;Password=…`), which takes a
            # user and a password that is a value: a script assigns `password=o.password;`, `getPass(a)` or
            # `null`. The words of a README are none either, when they are all there is, nor is the user's
            # name again on a host with no dot, as above.
            {connection_string(/[Pp]assword\s?=/), "database connection string with a password", password},
            {connection_string(/(?:PWD=|PWD =|Pwd=|Pwd =|pwd=|pwd =)/), "database connection string with a password", pwd},
            {/<machineKey [^>]{0,400}?(?:validation|decryption)Key="[0-9A-Fa-f]{32,}"/, "ASP.NET machineKey", /<machineKey /},
          ] of {Regex, String} | {Regex, String, Regex}).map { |entry| {Utf8.tolerant(entry[0]), entry[1], Utf8.tolerant(entry[2]?), TextSieve.needs(entry[0])} }
        end

        # `prefix` with each of the hex digits behind it: `TextSieve` asks for four letters.
        private def self.hex_behind(prefix : String) : String
          "0123456789abcdef".each_char.join('|') { |digit| "#{prefix}#{digit}" }
        end

        # `prefix` behind each way to give a value to a name that ends in `key`. Written out, which a look-behind
        # and `TextSieve` both ask for.
        private def self.behind_key(prefix : String, names = {"[Kk]ey", "KEY"}) : String
          signs = {'"', '\'', '`'}.flat_map { |quote| ["=", " = ", ":", ": "].map { |sign| "#{sign}#{quote}" } }
          signs.concat({"=", %q(":"), %q(": "), "':'", "': '", %q([\\]":[\\]")})
          signs.flat_map { |sign| names.to_a.map { |name| "#{name}#{sign}#{prefix}" } }.join('|')
        end

        private API_KEY_NAMES = {"[Aa]pi[Kk]ey", "[Aa]pi_key", "[Aa]pi-[Kk]ey", "API_KEY", "APIKEY", "[Ss]ecret[Kk]ey", "[Ss]ecret_key", "SECRET_KEY",
                                 "[Ss]eek[Kk]ey", "seek_key", "SEEK_KEY"}

        # By the name of its password, `key`.
        private def self.connection_string(key : Regex) : Regex
          /\b(?:[Dd]ata [Ss]ource|[Ss]erver|[Aa]ddress|[Hh]ost)\s?=\s?(?!localhost|127\.|\(|\.[;\\]|\[|<|\{)(?>([^;"'<>\r\n=.]{1,200});|[^;"'<>\r\n=]{1,200};)(?:[^;"'<>\r\n=]{1,60}=[^;"'<>\r\n]{0,200};){0,6}?\s?(?:[Uu]ser(?:\s?I[Dd]|\s?id|[Nn]ame)?|UID|[Uu]id)\s?=\s?([^;"'<>\r\n]{1,128})(?:;[^;"'<>\r\n=]{1,60}=[^;"'<>\r\n]{0,200}){0,6}?;\s?#{key}\s?(?![\w$]{1,20}\.[A-Za-z_$][\w$.]{0,60}+[;,)|]|[A-Za-z_$][\w$.]{0,60}+(?:[(\[](?:["'\])]|[\w$.]{1,60}+[(\[\]),+])|\+["'])|(?(1)\2(?![^;"'<>\s\\&])|(?!))|(?:null|undefined|void|this|new|await)\b|[*<{$%#\[(]|1234\d{0,6}+(?![^;"'<>\s\\&])|(?i:my|your|pass|pwd|secret|change|xxx)|(?i:p[a@4]ssw[0o]rd|passwd|pass|pwd|secret|new|enter|str[0o]ng|username|user|database|db|root|admin|super|the|app|some|random|test|example|string|here|redacted|postgres|mysql|mongo|tiger|sa|[_\-]){1,12}+[\d!]{0,4}+(?![^;"'<>\s\\&]))[^;"'<>\s\\&]{4,128}/
        end

        # A Google API key, held OUT of PATTERNS for the reason a JWT is (below): Google issues
        # `AIza…` to be put in the page. Maps, Firebase and YouTube embeds all carry one, so at High
        # it fired on every site drawing a map. It is still worth a look, because a key with no
        # referrer or API restriction can be used, and billed, from anywhere. So it is its own
        # Low code (`google_api_key_in_body` / `google_api_key_in_ws`).
        class_getter google_api_key : {Regex, String} { {Utf8.tolerant(/\bAIza[0-9A-Za-z_\-]{35}(?![0-9A-Za-z_\-])/), "Google API key"} }

        # A JSON Web Token, held OUT of PATTERNS on purpose.
        #
        # Every shape above is one a server has no business sending to a browser, so finding one
        # is a disclosure. A JWT is the opposite: handing the client a token IS the design. A
        # login response, a refresh call, an RSC payload, a WebSocket auth frame — all deliver a
        # JWT over TLS to exactly the party it was minted for. Scoring that alongside a leaked AWS
        # key meant the High tier fired on essentially every authenticated app, and a High that
        # fires everywhere is a High nobody reads.
        #
        # It is still worth surfacing WHERE tokens flow, so the body/WebSocket rules report it as
        # its own Info-severity code (`jwt_in_body` / `jwt_in_ws`) rather than dropping it. That
        # also keeps it independently dismissible: muting routine token traffic on a host no
        # longer mutes a genuine key leak on the same host.
        #
        # Each segment ≥10 chars keeps random dotted tokens out; "eyJ" (base64url for `{"`) is the
        # distinctive first-byte anchor. Token weaknesses themselves (alg:none, missing exp, …)
        # are the separate `jwt` rule, which decodes the tokens a flow AUTHENTICATES with.
        #
        # `{10}` and then `*` for the reason `SecretInUrl.jwt_value` gives.
        class_getter jwt : {Regex, String} { {Utf8.tolerant(/\beyJ[A-Za-z0-9_\-]{10}[A-Za-z0-9_\-]*\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b/), "JSON Web Token"} }
      end
    end
  end
end
