require "socket"
require "./rule"
require "./cookie_date"
require "./shared_cache"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Names of cookies, and what others begin with, without case. By length and by first letter: each crumb
      # of a request is looked up, and comparing it with every name in turn cost more than reading it.
      class CookieNames
        def initialize(names : Enumerable(String), openings : Enumerable(String))
          @names = Array(Array(Bytes)).new(names.max_of(&.bytesize) + 1) { [] of Bytes }
          names.each { |name| @names[name.bytesize] << name.to_slice }
          @openings = Array(Array(Bytes)).new(128) { [] of Bytes }
          openings.each { |text| @openings[text.byte_at(0)] << text.to_slice }
        end

        def includes?(name : Bytes) : Bool
          return false if name.empty?
          same = @names[name.size]?
          return true if same && same.any? { |known| AsciiBytes.starts_with_ci?(name, known) }
          @openings[AsciiBytes.downcase(name[0])]?.try(&.any? { |text| AsciiBytes.starts_with_ci?(name, text) }) || false
        end
      end

      # Set-Cookie flag hygiene (category "cookies"): Secure / HttpOnly / SameSite, the
      # SameSite=None-without-Secure misconfiguration, and the browser-enforced `__Host-`/
      # `__Secure-` cookie-prefix rules. Response-gated. The name is split from the attribute
      # segments so a cookie literally named "samesite"/"secure" can't masquerade as a flag.
      #
      # Expiry attributes suppress hygiene only when they establish a deletion. Invalid dates
      # cannot prove deletion, and a valid Max-Age overrides Expires regardless of order.
      #
      # Also scores the cookie's Domain= SCOPE, which is hygiene of a different kind: not a
      # missing flag but a deliberately widened audience (see `broad_domain`).
      # Partitioned and HTTP-prefix requirements:
      # https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie
      # These report configuration defects; prefix/CHIPS enforcement depends on the browser.
      class Cookies < Rule
        def info : RuleInfo
          RuleInfo.new("cookies", "Cookie flags",
            "Checks Set-Cookie flags, SameSite values, Partitioned, security prefixes (including __Http-), and parent Domain scope.",
            Category::COOKIES)
        end

        # A __Host- cookie is browser-rejected unless it is Secure, Path=/, and has NO Domain;
        # a __Secure- cookie is rejected unless Secure. A violation means the security intent
        # silently fails (the cookie is dropped), so it is a distinct, higher-signal issue.
        HOST_PREFIX   = "__Host-"
        SECURE_PREFIX = "__Secure-"

        # Cookies a CDN, a bot manager or a load balancer adds on its own: no session of the
        # application's, and nothing its code can set a flag on. Exact names, except where the vendor
        # issues a family under one prefix. `AWSELBAuthSessionCookie-0` is none of them: a load balancer
        # that signs its visitors in keeps the login there.
        #
        # Of the names that say less: Imperva's (`reese84`, `___utmvc`), those of the clouds of Alibaba, Huawei
        # and Tencent, Baishan's `BEC`, PIOLINK's, Reblaze's, Citrix's, Kasada's, Azure Front Door's (`ASLBSA`).
        # Korean monitoring agents number a browser as well (`WMONID`, `elevisor_for_j2ee_uid`).
        EDGE = CookieNames.new(
          {"cf_clearance", "_cfuvid", "datadome", "bm_sv", "bm_sz", "bm_mi", "bm_so", "bm_s", "bm_ss", "bm_lso",
           "ak_bmsc", "_abck", "sbsd", "sbsd_o", "aka_a2", "gclb", "gaesa", "pxcts", "tipmix",
           "x-ms-routing-name", "awselb", "awselbcors", "aws-waf-token", "cookiesession1",
           "ak-inject-mpulse", "akamai_generated_location", "barra_counter_session", "kp_uidz", "scouter", "wmonid", "whatap",
           "reese84", "aliyungf_tc", "hwwafsesid", "hwwafsestime", "tgw_l7_route", "bec", "waf", "piolinkweb", "rbzid", "rbzsessionid",
           "kp_uidz-ssn", "aslbsa", "aslbsacors", "ingresscookie", "heroku-session-affinity", "__vdpl", "elevisor_for_j2ee_uid"},
          {"__cf", "awsalb", "arraffinity", "applicationgatewayaffinity", "bigipserver",
           "incap_ses_", "visid_incap_", "nlbi_", "__ddg", "_px", "akacd_", "akaalb_", "akavpau_", "akaas_",
           "bni_", "f5avr", "_fs_ch_st_", "_fs_ch_cp_", "___utmv", "acw_", "qrator_", "citrix_ns_id", "sucuri_cloudproxy_uuid_", "waf_captcha_"})

        def self.edge?(name : String) : Bool
          edge?(name.to_slice)
        end

        # Over bytes: `CacheableApi.app_cookie?` asks it of every crumb of a Cookie line.
        def self.edge?(name : Bytes) : Bool
          EDGE.includes?(name) || f5?(name)
        end

        # F5 BIG-IP ASM: `TS` and a hex id in lower case (`TS01a2b3c4`, `TS5bc5f3e3027`).
        private def self.f5?(name : Bytes) : Bool
          return false unless name.size.in?(8..13) && name[0] == 'T'.ord && name[1] == 'S'.ord
          id = name[2..]
          id.all? { |b| b.unsafe_chr.ascii_number? || b.unsafe_chr.in?('a'..'f') } && id.any?(&.unsafe_chr.ascii_number?)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          lines = resp.headers.get_all("Set-Cookie")
          return if lines.empty?
          embedded = embedded?(ctx)
          lines.each do |raw|
            segs = raw.split(';')
            nv = segs[0]
            eq = nv.index('=')
            name = (eq ? nv[0...eq] : nv).strip
            next if eq.nil? || name.empty?
            # A cookie being deleted holds no secret — skip its hygiene (avoids logout/reset FPs).
            next if Cookies.deletion?(segs, ctx) || Cookies.refused?(segs, ctx)
            flags = {} of String => String
            # Attribute names are exact and case-insensitive; values retain case (Path is
            # case-sensitive).
            segs.each_with_index do |seg, index|
              next if index == 0
              key, _, val = seg.partition('=')
              flags[key.strip.downcase] = val.strip
            end

            # Scope, not flags: a Domain= naming a PARENT of the request host ships this cookie
            # to every sibling subdomain too. Emitted with Detection.new rather than the
            # `cookie` helper because that helper fixes the evidence at the bare cookie name,
            # and the operator needs to see WHICH domain it was widened to.
            # NOT for a __Host- cookie: that prefix forbids Domain outright, so the browser
            # REJECTS the whole cookie — it is shared with nobody, so the "widened audience"
            # claim would be false here. `check_prefix` already reports that as
            # cookie_prefix_violation; a broad-domain finding on top of it is a pure FP.
            # Nor for an analytics or edge cookie, which holds nothing that a sibling could use.
            tracking = CacheableApi.tracking?(name.to_slice)
            if !tracking && !name.starts_with?(HOST_PREFIX) && (dom = broad_domain(ctx, flags))
              acc << Detection.new("cookie_broad_domain", Category::COOKIES, ctx.host, ctx.url,
                "Cookie scoped to a parent domain", Store::Severity::Info,
                "#{name} (Domain=#{dom})", ctx.fid)
            end

            has_secure = flags.has_key?("secure")
            prefixed = check_prefix(ctx, name, flags, has_secure, acc)

            samesite = flags["samesite"]?.try(&.downcase)
            visit = embedded && !login?(name, nv)
            check_secure(ctx, name, visit, acc) if ctx.scheme == "https" && !has_secure && !prefixed && !needs_secure?(flags, samesite)
            unless flags.has_key?("httponly") || visit || script_read_csrf?(name) || tracking || setting?(name, nv)
              acc << cookie(ctx, "cookie_no_httponly", "Cookie without HttpOnly flag", Store::Severity::Low, name)
            end
            if samesite.nil?
              # The edge's are not the application's to set.
              acc << cookie(ctx, "cookie_no_samesite", "Cookie without SameSite attribute", Store::Severity::Low, name) unless Cookies.edge?(name)
            elsif !{"none", "lax", "strict"}.includes?(samesite)
              acc << cookie(ctx, "cookie_invalid_samesite", "Cookie has an invalid SameSite attribute",
                Store::Severity::Low, name)
            elsif samesite == "none" && !has_secure
              # SameSite=None REQUIRES Secure; browsers reject the cookie otherwise.
              acc << cookie(ctx, "cookie_samesite_none_insecure",
                "Cookie SameSite=None without Secure", Store::Severity::Medium, name)
            end
            if flags.has_key?("partitioned") && !has_secure && samesite != "none"
              acc << cookie(ctx, "cookie_partitioned_insecure", "Partitioned cookie without Secure",
                Store::Severity::Medium, name)
            end
          end
        end

        # An answer to what a page loaded from another site: the pixel, script or frame of an ad exchange
        # or a measuring service. The cookie it sets there numbers a browser (`TDID`, `uid`, `khaos`),
        # unless its name says it is a login, or the value is a token. A front end that signs somebody in at
        # an API of another site sends a password there. What a frame of such a service asks its own host for
        # is no `cross-site` request, but Chrome tells there too that the site of the page is another one.
        private def embedded?(ctx : Context) : Bool
          headers = ctx.req.headers
          (headers.get?("Sec-Fetch-Site").try(&.strip) == "cross-site" || !headers.get?("Sec-Fetch-Storage-Access").nil?) &&
            !headers.get?("Sec-Fetch-Dest").try(&.strip).in?(nil, "document") &&
            !(ctx.req.method == "POST" && ctx.request_body_text.try { |body| signs_in?(body) })
        end

        # A field of a form, of JSON or of XML that has a value, and the names of what a sign-in sends.
        class_getter field_sent : Regex { Utf8.tolerant(/(?:\A\s*+|[&{,]\s*+|<(?:\w{1,20}:)?)\\{0,3}"?([\w.\-\[\]%$]{2,120})\\{0,3}"?\s*+[:=>]\s*+(?!(?:\\{0,3}"\\{0,3}"|null|\{|\[|&|<|\z))(?:"([\w.\-\[\]$]{2,120})"\s*+,\s*+"value"\s*+:\s*+"(?!"))?|\bname="([\w.\-\[\]$]{2,120})"\r\n\r\n(?!\r\n)/) }
        MAX_FIELDS = 200

        private def signs_in?(body : String) : Bool
          read = 0
          body.scan(Cookies.field_sent) do |m|
            return false if (read += 1) > MAX_FIELDS
            name = m[2]? || m[1]? || m[3]
            name = name.gsub(/%[0-9a-f]{2}/i, "").downcase.delete("^a-z0-9")
            return true if SecretInUrl.password_name?(name) || Cookies.login_field.matches?(name)
          end
          false
        end

        # A code, and a password that the page made something else of first.
        class_getter login_field : Regex { /\Aotp(?:code)?\z|passw(?:or)?d(?:hash|md5|sha|enc|digest|crypt)/ }

        # The pair of tokens a sign-in gives, whatever they look like.
        TOKEN_PAIR = {"access", "refresh"}

        # Does the `name=value` of this cookie hold a JWT, as it is, quoted or behind a `Bearer%20`?
        def self.token?(pair : String) : Bool
          pair.includes?("eyJ") && Cookies.jwt.matches?(Utf8.subject(pair))
        end

        class_getter jwt : Regex { /eyJ[A-Za-z0-9_\-]{6,}+\.[A-Za-z0-9_\-]{6,}+\.[A-Za-z0-9_\-]{6,}/ }

        private def login?(name : String, pair : String) : Bool
          SharedCache.session_ish.matches?(Utf8.subject(name)) || TOKEN_PAIR.includes?(name.downcase) || Cookies.token?(pair)
        end

        # A flag, a country, a language or a currency: nothing that a script could steal. Not of a cookie named
        # after a session, which a poor generator may number `1`.
        class_getter setting_value : Regex { /\A"?(?:[\w.\-]{1,2}|(?i:true|false|yes|off|null|none)|[a-z]{2}[\-_][A-Za-z]{2,4}|[A-Z]{3})"?\z/ }

        private def setting?(name : String, pair : String) : Bool
          Cookies.setting_value?(pair) && !login?(name, pair)
        end

        def self.setting_value?(pair : String) : Bool
          setting_value.matches?(Utf8.subject(pair.partition('=')[2].strip))
        end

        # What a cookie says in words of nobody's login, in the place of one: `auth_status=NOT_AUTHENTICATED`. Or when it
        # ends. Two words alone are a name (`login=ann-smith`), and `LOGGED_IN` is somebody.
        class_getter state : Regex do
          no = /not|anon(?:ymous)?|guest|(?:logged)?out|logout|expired|inactive|invalid|unauth(?:enticated|orized)|unregistered|unknown|none|null/i
          word = /[A-Za-z]{2,16}/
          between = /[_\-]|%20/
          day = /(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)[a-z]{0,6},?(?: |%20)[\w :%\-]{8,40}/
          /\A"?(?:(?:(?:#{word})(?:#{between})){0,3}(?:#{no})(?:(?:#{between})(?:#{word})){0,3}|#{day})"?\z/
        end

        def self.state?(value : String) : Bool
          state.matches?(Utf8.subject(value.strip))
        end

        # A cookie that browsers refuse without Secure has a finding of its own that says so, and is
        # never sent, so the generic one adds nothing. A prefixed cookie is the same case.
        private def needs_secure?(flags : Hash(String, String), samesite : String?) : Bool
          samesite == "none" || flags.has_key?("partitioned")
        end

        # Losing a cookie of the edge's, a tracker's or a display setting over HTTP gives nobody a
        # session. Nor is HttpOnly asked of them (`check`): the page's script reads the last two, and
        # the first is not the application's to set.
        private def check_secure(ctx : Context, name : String, visit : Bool, acc : Array(Detection)) : Nil
          title, sev =
            if Cookies.edge?(name)
              {"CDN or load balancer cookie without Secure flag", Store::Severity::Low}
            elsif CacheableApi.tracking?(name.to_slice)
              {"Analytics or display cookie without Secure flag", Store::Severity::Low}
            elsif visit
              {"Cookie of an embedded service without Secure flag", Store::Severity::Low}
            else
              {"Cookie without Secure flag", Store::Severity::Medium}
            end
          acc << cookie(ctx, "cookie_no_secure", title, sev, name)
        end

        # Whether every browser drops the cookie because its `Domain` is neither the host nor a parent of
        # it (RFC 6265 §5.3): Azure App Service names its own host there on an answer that a proxy serves
        # under another. Not asked of an address, a bare machine name or a test domain, where a tester
        # reaches a production configuration by the side door, and a request may name the site in its
        # `Host` and go somewhere else.
        def self.refused?(segs : Array(String), ctx : Context) : Bool
          return false if side_door?(ctx.host)
          domain = nil.as(String?)
          segs.each_with_index do |seg, index|
            next if index == 0
            key, _, val = seg.partition('=')
            domain = val.strip.lchop('.').downcase if key.strip.compare("domain", case_insensitive: true) == 0
          end
          return false if domain.nil? || domain.empty?
          named = ctx.req.headers.get?("Host").try(&.strip.partition(':')[0])
          !covers?(domain, ctx.host) && !(named && covers?(domain, named))
        end

        private def self.covers?(domain : String, host : String) : Bool
          host = host.downcase
          host == domain || host.ends_with?(".#{domain}")
        end

        private def self.side_door?(host : String) : Bool
          !host.includes?('.') || Socket::IPAddress.valid?(host) || TEST_DOMAINS.any? { |domain| host.downcase.ends_with?(domain) }
        end

        TEST_DOMAINS = {".localhost", ".test", ".local", ".internal"}

        # Whether a `Set-Cookie`, split at its semicolons, takes the cookie away: an empty value, or an
        # expiry that has passed. The last valid expiry attribute wins and Max-Age takes precedence
        # over Expires (RFC 6265 §5.2/§5.3).
        def self.deletion?(segs : Array(String), ctx : Context) : Bool
          return true if segs[0].partition('=')[2].strip.in?("", %(""))
          max_age = nil.as(Bool?)
          expires = nil.as(Time?)
          segs.each_with_index do |seg, index|
            next if index == 0
            key, _, val = seg.partition('=')
            case key.strip.downcase
            when "max-age"
              parsed = max_age_delete?(val.strip)
              max_age = parsed unless parsed.nil?
            when "expires"
              parsed = CookieDate.parse(val)
              expires = parsed unless parsed.nil?
            end
          end
          max_age.nil? ? !!expires.try(&.<=(ctx.answered_at)) : max_age
        end

        # Double-submit CSRF cookies that the page's own script must READ to echo the token into a
        # request header: Angular and Axios read `XSRF-TOKEN` (Laravel and Spring Security issue
        # it for them), and Django's `csrftoken` is read the same way. HttpOnly would break the
        # protection, and the token is useless to an attacker who cannot also send the cookie, so
        # its absence is the framework's design rather than a finding. Exact names only, after a
        # security prefix: a `_csrf` secret cookie (csurf) is never read by script and stays checked.
        CSRF_READ_BY_SCRIPT = {"xsrf-token", "csrftoken"}

        private def script_read_csrf?(name : String) : Bool
          bare = name.lchop(HOST_PREFIX).lchop(SECURE_PREFIX)
          CSRF_READ_BY_SCRIPT.includes?(bare.downcase)
        end

        # Max-Age with a non-positive value (0 or negative) — an immediate deletion (RFC 6265).
        # Attribute value is already stripped. A leading plus or embedded junk is invalid.
        private def self.max_age_delete?(value : String) : Bool?
          digits = value.starts_with?('-') ? value.byte_slice(1) : value
          return nil if digits.empty? || !digits.each_byte.all? { |b| b >= 48 && b <= 57 }
          # No integer conversion: huge positive lifetimes remain live, negatives delete.
          value.starts_with?('-') || digits.each_byte.all? { |b| b == 48 }
        end

        # Validate a __Host-/__Secure- prefixed cookie against its browser-enforced rules;
        # emits one `cookie_prefix_violation` listing every unmet requirement. Returns true when
        # the cookie carries a recognised prefix (so the generic Secure check stands down).
        private def check_prefix(ctx : Context, name : String, flags : Hash(String, String),
                                 has_secure : Bool, acc : Array(Detection)) : Bool
          host_prefix = name.starts_with?(HOST_PREFIX)
          http_prefix = name.starts_with?("__Http-") || name.starts_with?("__Host-Http-")
          return false unless host_prefix || http_prefix || name.starts_with?(SECURE_PREFIX)
          missing = [] of String
          missing << "Secure" unless has_secure
          missing << "HttpOnly" if http_prefix && !flags.has_key?("httponly")
          if host_prefix
            missing << "Path=/" unless flags["path"]? == "/"
            missing << "no Domain" if flags.has_key?("domain")
          end
          emit_prefix(ctx, name, missing, acc) unless missing.empty?
          true
        end

        # The unmet requirements are joined with " + ", NOT ", ": every cookie code accumulates
        # its evidence across a (code, host) group, and that merge splits the stored string on
        # ", " to dedup (Store.merge_evidence). A ", "-joined requirement list would be torn into
        # bogus fragments ("Path=/" as if it were another cookie's evidence), so the separator
        # inside one cookie's label has to be something the merge does not split on.
        private def emit_prefix(ctx : Context, name : String, missing : Array(String), acc : Array(Detection)) : Nil
          acc << cookie(ctx, "cookie_prefix_violation", "Cookie violates its security prefix requirements",
            Store::Severity::Medium, "#{name}: needs #{missing.join(" + ")}")
        end

        # The cookie's Domain= — normalised, leading "." dropped — when it scopes the cookie to a
        # STRICT PARENT of the request host; nil otherwise. `app.example.com` setting
        # `Domain=example.com` also sends the cookie to `anything-else.example.com`, so one
        # attacker-influenced sibling (a subdomain takeover, a vulnerable app next door) can read
        # the session or toss a cookie back. Info, not a finding: a broad Domain is frequently
        # deliberate (SSO shared across subdomains), so this is a hardening note.
        #
        # Only the STRICT widening fires, which is what keeps it quiet:
        #   * host == domain — the apex serving its own cookie — is the common, intended shape,
        #     and flagging it would put an Info on nearly every site.
        #   * a Domain that does not cover the host at all is browser-REJECTED, so the cookie is
        #     never shared with anyone and there is nothing to report.
        #   * no Domain attribute is a host-only cookie: correctly scoped by construction.
        # Domain values and the host are compared case-insensitively.
        private def broad_domain(ctx : Context, flags : Hash(String, String)) : String?
          domain = flags["domain"]?.try(&.downcase)
          return nil if domain.nil? || domain.empty?
          # A single leading dot is the RFC 2965 spelling of the same scope (".example.com"),
          # not a different domain — normalise it away so the evidence reads consistently.
          domain = domain.lchop('.')
          return nil if domain.empty?
          # Browsers reject a cookie scoped to a single-label public suffix such as `com` or
          # `localhost`; it cannot reach sibling hosts, so there is no widened audience.
          return nil unless domain.includes?('.')
          host = ctx.host.downcase
          (host != domain && host.ends_with?(".#{domain}")) ? domain : nil
        end

        private def cookie(ctx : Context, code : String, title : String, sev : Store::Severity, name : String) : Detection
          Detection.new(code, Category::COOKIES, ctx.host, ctx.url, title, sev, name, ctx.fid)
        end
      end
    end
  end
end
