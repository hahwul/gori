require "html"
require "socket"
require "./rule"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Security response headers (category "headers"): HSTS on HTTPS, and the document-only
      # CSP / X-Frame-Options / X-Content-Type-Options / Referrer-Policy / Permissions-Policy
      # checks (gated on text/html upstream). Response-gated.
      class SecurityHeaders < Rule
        # Powerful features whose allow-all (`*` / `(*)`) is worth a Low finding. Keep short —
        # only sensors / payment / clipboard that change attacker capability when any origin can use them.
        RISKY_PERMISSIONS = Set{
          "camera", "microphone", "geolocation", "payment", "usb",
          "display-capture", "clipboard-read",
        }

        # HSTS max-age under 1 day is almost always a mistake (or intentional disable-in-progress).
        # Longer "short" thresholds (e.g. 6 months) are too noisy during staged rollouts.
        SHORT_HSTS_MAX_AGE = 86_400_i64
        private HSTS_MAX_AGE       = "max-age".to_slice

        # Every Referrer-Policy token a browser recognises. A comma-separated field is a fallback
        # list for older clients: the LAST recognised token wins, including across repeated
        # physical fields after HTTP field combination. Unknown tokens do not displace the last
        # recognised one.
        REFERRER_POLICIES = Set{
          "no-referrer", "no-referrer-when-downgrade", "origin",
          "origin-when-cross-origin", "same-origin", "strict-origin",
          "strict-origin-when-cross-origin", "unsafe-url",
        }

        def info : RuleInfo
          RuleInfo.new("security_headers", "Security headers",
            "Checks for missing or weak HSTS, CSP (including CSP3 script directives, report-only and missing base-uri), " \
            "X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, and " \
            "Cross-Origin-Opener-Policy.",
            Category::HEADERS)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          check_hsts(ctx, resp, acc)
          return unless ctx.html? && rendered_document?(resp.status)
          check_doc_headers(ctx, resp.headers, acc) unless unseen_page?(ctx, resp.status) || no_page?(ctx, resp)
        end

        private def check_hsts(ctx : Context, resp : Proxy::Codec::RawResponse, acc : Array(Detection)) : Nil
          # RFC 6797 §8.1: a UA never notes an IP-literal host as a Known HSTS Host, so on
          # `https://10.0.0.5` the header can do nothing and its absence is no finding.
          # Nor is it one on a 304: some servers send only the validators there (Apache drops the
          # rest), and the browser goes on using the headers of the 200 it has. An error says nothing
          # about the host either: nginx leaves `add_header` out of a 4xx or 5xx unless it says `always`.
          hsts = resp.headers.get_all("Strict-Transport-Security").first? # RFC 6797 §8.1: UA honours the FIRST STS header
          return unless ctx.scheme == "https" && resp.status != 304 && (hsts || resp.status < 400)
          return if Socket::IPAddress.valid?(ctx.host.lchop('[').rchop(']'))
          # Parse max-age ONCE and branch on the Int64? — the disabled/short/evidence path used
          # to call hsts_max_age up to three times for the same value, and each call scrubs,
          # downcases, and runs a PCRE match. Every HTTPS response with HSTS reaches this.
          age = hsts.try { |v| SecurityHeaders.hsts_max_age(v) }
          if hsts.nil? || age.nil? || age == 0
            acc << hdr(ctx, "missing_hsts", "Missing or disabled HSTS header", Store::Severity::Medium)
          elsif age < SHORT_HSTS_MAX_AGE
            acc << hdr(ctx, "short_hsts", "HSTS max-age is under 1 day", Store::Severity::Low,
              "max-age=#{age}")
          end
        end

        # CSP / X-Frame-Options / X-Content-Type-Options / Referrer-Policy / Permissions-Policy all
        # govern how a browser RENDERS a document. A 3xx redirect is never rendered — the UA follows
        # it — and a 204/304 carries no body, so their "missing" document headers are pure noise
        # (the real target 200 / error page is captured as its own flow and checked there). A 4xx/5xx
        # error page IS a rendered document (framable, may reflect XSS), so it keeps the checks.
        # HSTS is unaffected: it applies to any HTTPS response, redirects included, and is checked above.
        private def rendered_document?(status : Int32) : Bool
          !((300..399).includes?(status) || status == 204)
        end

        # An error page that answers an image, a script or an XHR: the browser says what it wanted it
        # for, and no one sees the page. Nor any page that came back for an image, a script or a font. One
        # that a script fetched may be a page all the same (PJAX), so there the status decides.
        private def unseen_page?(ctx : Context, status : Int32) : Bool
          wanted = ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip.downcase) || return false
          return true if wanted.in?("image", "script", "style", "font", "video", "audio", "track", "manifest", "worker", "sharedworker")
          status >= 400 && !wanted.in?("document", "iframe", "frame", "embed", "object")
        end

        # Labelled HTML by a framework's default, with no page in it: the answer to a preflight
        # (Flask and Express send `text/html`), or an empty beacon answer from PHP. Nor is a download one.
        private def no_page?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          return true if ctx.req.method == "OPTIONS" || MimeConfusion.download?(resp)
          return false if ctx.req.method == "HEAD"
          if length = resp.headers.get?("Content-Length")
            return length.strip == "0"
          end
          return false if !ctx.row.state.complete? || ctx.detail.response_body_truncated?
          return true if untagged?(ctx)
          # Chunks are stored as they came, so an empty answer in chunks has a body to decode.
          return ctx.body_text.try(&.blank?) != false unless ctx.detail.response_body.nil?
          # HTTP/2 ends the stream instead. An import without bodies looks the same, so only a flow
          # the proxy saw counts.
          !!ctx.row.source.try(&.proxy?) && !ctx.detail.http_version.starts_with?("HTTP/1")
        end

        # `success`, or JSON, for a script that asked. A fragment of a page has tags, and a body that could not
        # be decoded says nothing.
        private def untagged?(ctx : Context) : Bool
          return false unless ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip) == "empty"
          (text = ctx.body_text) ? !text.includes?('\u{FFFD}') && !SecurityHeaders.any_tag.matches?(text) : false
        end

        class_getter any_tag : Regex { Utf8.tolerant(/<[a-z!?\/]/i) }

        # Another site has the page in a frame, as it is made for (an advertisement, a payment form). Whether
        # it may is a question for a page that is opened, or that says both.
        private def framed_by_another?(ctx : Context) : Bool
          framed?(ctx) && ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip) == "cross-site"
        end

        private def opened_securely?(ctx : Context) : Bool
          ctx.scheme == "https" && !framed?(ctx)
        end

        private def framed?(ctx : Context) : Bool
          ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip.downcase.in?("iframe", "frame", "embed", "object")) || false
        end

        # HSTS with no max-age, max-age=0 (RFC 6797: instructs the UA to DROP the policy), a
        # malformed value, or a duplicate max-age directive is effectively disabled. Match the
        # directive NAME and its whole decimal value: the old unanchored PCRE read
        # `x-max-age=0; max-age=31536000` as disabled and `max-age=31536000junk` as valid.
        # This is a byte parser rather than `split(';')`: HSTS runs on every HTTPS response, and
        # the captured header projection may contain invalid UTF-8. It allocates nothing, never
        # sanitizes the wire bytes (P7), and accumulates with an explicit Int64 overflow guard.
        # The normal valid-header path is ~6x faster than the old PCRE and 144 B lighter
        # (bench/probe_security_headers_bench).
        def self.hsts_max_age(value : String) : Int64?
          bytes = value.to_slice
          found = false
          parsed = nil.as(Int64?)
          start = 0
          loop do
            finish = byte_index(bytes, start, 0x3b_u8) # ;
            left = skip_ows(bytes, start, finish)
            eq = byte_index(bytes, left, 0x3d_u8, finish) # =
            name_end = trim_ows_end(bytes, left, eq)

            if max_age_name?(bytes, left, name_end)
              return nil if found # RFC 6797 §8.1: duplicate directives invalidate the field
              found = true
              return nil if eq == finish # max-age with no value
              bounds = hsts_value_bounds(bytes, eq + 1, finish) || return nil
              parsed = decimal_i64(bytes, bounds[0], bounds[1]) || return nil
            end

            break if finish == bytes.size
            start = finish + 1
          end
          found ? parsed : nil
        end

        private def self.max_age_name?(bytes : Bytes, start : Int32, finish : Int32) : Bool
          finish - start == HSTS_MAX_AGE.size &&
            AsciiBytes.starts_with_ci?(bytes[start, HSTS_MAX_AGE.size], HSTS_MAX_AGE)
        end

        # Value bounds after OWS and one optional matching quote pair. A one-sided quote makes the
        # directive invalid; quotes are syntax and are excluded from the returned half-open span.
        private def self.hsts_value_bounds(bytes : Bytes, start : Int32, finish : Int32) : {Int32, Int32}?
          left = skip_ows(bytes, start, finish)
          right = trim_ows_end(bytes, left, finish)
          return nil if left == right
          opens = bytes.unsafe_fetch(left) == 0x22_u8
          closes = bytes.unsafe_fetch(right - 1) == 0x22_u8
          return {left, right} unless opens || closes
          return nil unless opens && closes && right - left >= 2
          {left + 1, right - 1}
        end

        private def self.decimal_i64(bytes : Bytes, start : Int32, finish : Int32) : Int64?
          return nil if start == finish
          value = 0_i64
          i = start
          while i < finish
            byte = bytes.unsafe_fetch(i)
            return nil unless 0x30_u8 <= byte <= 0x39_u8
            digit = (byte - 0x30_u8).to_i64
            return nil if value > (Int64::MAX - digit) // 10
            value = value * 10 + digit
            i += 1
          end
          value
        end

        private def self.byte_index(bytes : Bytes, start : Int32, needle : UInt8,
                                    finish : Int32 = bytes.size) : Int32
          i = start
          while i < finish && bytes.unsafe_fetch(i) != needle
            i += 1
          end
          i
        end

        private def self.skip_ows(bytes : Bytes, start : Int32, finish : Int32) : Int32
          i = start
          while i < finish && ows?(bytes.unsafe_fetch(i))
            i += 1
          end
          i
        end

        private def self.trim_ows_end(bytes : Bytes, start : Int32, finish : Int32) : Int32
          i = finish
          while i > start && ows?(bytes.unsafe_fetch(i - 1))
            i -= 1
          end
          i
        end

        private def self.ows?(byte : UInt8) : Bool
          byte == 0x20_u8 || byte == 0x09_u8
        end

        # What `assess_csp` says of a page's policies: what they leave a script, whether one sets `base-uri`,
        # whether one lists scripts, and whether framing is limited.
        private alias Assessed = {ScriptCapability, Bool, Bool, Bool?}

        # The header's policies, and with them the page's own where the header's leave something to find:
        # the browser enforces both.
        private def with_own_csp(ctx : Context, csps : Array(String)) : {Array(String), Assessed}
          assessed = assess_csp(csps)
          weak_script, base_uri, resource_sources, _ = assessed
          return {csps, assessed} if weak_script.none? && (base_uri || !resource_sources)
          own = meta_csps(ctx)
          own.empty? ? {csps, assessed} : {csps, assess_csp(csps + own)}
        end

        private def check_doc_headers(ctx : Context, h, acc : Array(Detection)) : Nil
          # A field can carry several comma-separated policies. The browser enforces each one
          # independently, just as it does when an intermediary leaves them as separate fields.
          csps = h.get_all("Content-Security-Policy")
          csps, assessed = csps.empty? ? {meta_csps(ctx), nil} : with_own_csp(ctx, csps)
          if first_csp = csps.first?
            weak_script, base_uri, resource_sources, framed_ok = assessed || assess_csp(csps)
            unless weak_script.none?
              acc << hdr(ctx, "weak_csp", "Weak Content-Security-Policy", Store::Severity::Low, weak_csp_evidence(first_csp, weak_script))
            end
            # base-uri is one of the few directives with NO fallback to default-src: omit it and
            # the document's base URL stays attacker-controllable. An injected `<base href>` (a
            # single tag, no script execution needed) re-points every RELATIVE script/resource URL
            # at the attacker's origin, so a carefully allowlisted script-src is walked around
            # rather than broken. Google's CSP Evaluator flags the same gap. Only asked of the
            # ENFORCING policy (this branch) — a report-only header blocks nothing, and the
            # report-only-only case already gets csp_report_only.
            #
            # Gated on there being a script allowlist to WALK AROUND — script-src-elem or its
            # fallbacks. A transport/clickjacking-only policy (`upgrade-insecure-requests`,
            # `frame-ancestors 'none'`) restricts no script source, and one that admits no script at
            # all (`default-src 'none'`, what Express puts on its own 404 page) has none to rebase, so
            # base-uri is moot in both; firing there would be pure noise.
            if !base_uri && resource_sources
              acc << hdr(ctx, "csp_missing_base_uri", "CSP without base-uri (base-tag hijacking)", Store::Severity::Low)
            end
          else
            # Report-Only alone does not enforce — flag that specifically instead of a bare
            # missing_csp so the analyst doesn't misread "has CSP" from the R-O header name.
            if h.get?("Content-Security-Policy-Report-Only")
              acc << hdr(ctx, "csp_report_only", "CSP is report-only (not enforced)", Store::Severity::Medium)
            else
              acc << hdr(ctx, "missing_csp", "Missing Content-Security-Policy", Store::Severity::Medium)
            end
          end
          check_framing(ctx, h, framed_ok, acc)
          unless SecurityHeaders.nosniff?(h)
            acc << hdr(ctx, "missing_x_content_type_options", "Missing X-Content-Type-Options: nosniff", Store::Severity::Low)
          end
          # Of the three Cross-Origin-* isolation headers, only COOP is worth a standalone
          # finding. COEP and CORP matter for `crossOriginIsolated` (SharedArrayBuffer, precise
          # timers) — a capability most sites neither have nor want, so flagging their absence is
          # pure noise. COOP absence is a real hardening gap on its own: without it a page opened
          # via window.open / target=_blank keeps a cross-origin `window.opener` reference, which
          # is the lever for tabnabbing and the browsing-context XS-Leaks. PRESENCE is the whole
          # test — any value counts, `unsafe-none` included: it is the browser default, so
          # flagging it would just re-report every unset document under a second code. Info, not
          # Low: broad hardening, not a directly exploitable defect. A browser ignores the header on
          # a page that came over plain http, and in a frame.
          if opened_securely?(ctx) && h.get?("Cross-Origin-Opener-Policy").nil?
            acc << hdr(ctx, "missing_coop", "Missing Cross-Origin-Opener-Policy", Store::Severity::Info)
          end
          check_referrer_policy(ctx, h, acc)
          check_permissions_policy(ctx, h, acc)
        end

        private def check_framing(ctx : Context, h, framed_ok : Bool?, acc : Array(Detection)) : Nil
          # A CSP frame-ancestors directive only substitutes for X-Frame-Options when it is
          # actually restrictive (not '*'). Only the enforcing CSP counts — Report-Only does not
          # block framing.
          # Only DENY / SAMEORIGIN actually restrict framing; the obsolete ALLOW-FROM (and any
          # other value) is ignored by modern browsers, so a present-but-ineffective XFO is no
          # protection — flag it too, not just a missing header (validate the value like XCTO).
          # The reverse holds too: a browser ignores X-Frame-Options once an enforcing policy has a
          # frame-ancestors, so one that admits any site undoes a SAMEORIGIN beside it.
          return if framed_by_another?(ctx) && !(framed_ok == false && xfo_protective?(h))
          if framed_ok == false
            acc << hdr(ctx, "missing_x_frame_options", "Missing or ineffective X-Frame-Options", Store::Severity::Low,
              xfo_protective?(h) ? "frame-ancestors admits any site and overrides X-Frame-Options" : nil)
          elsif !xfo_protective?(h) && !framed_ok
            acc << hdr(ctx, "missing_x_frame_options", "Missing or ineffective X-Frame-Options", Store::Severity::Low)
          end
        end

        # HTML's X-Frame-Options processing reads every field as one comma list and folds it into
        # a set of lowercased values. A server or proxy that adds the header twice sends
        # `SAMEORIGIN, SAMEORIGIN`, a set of one, which still restricts framing. A set of several
        # blocks every frame when any member is `deny`, `sameorigin` or `allowall`, and allows
        # all framing otherwise. One value must be `deny` or `sameorigin`.
        private def xfo_protective?(h) : Bool
          values = Set(String).new
          h.get_all("X-Frame-Options").each do |field|
            field.split(',') { |v| values << v.strip.downcase }
          end
          return values.any? { |v| {"deny", "sameorigin", "allowall"}.includes?(v) } if values.size > 1
          values.includes?("deny") || values.includes?("sameorigin")
        end

        # Fetch's "determine nosniff" takes the FIRST member of the combined field list, so a
        # doubled `nosniff, nosniff` (or a second field after a first `nosniff`) still disables
        # sniffing. Shared with MimeConfusion, which asks whether the browser will sniff at all.
        def self.nosniff?(h : Proxy::Codec::HeaderList) : Bool
          first = h.get_all("X-Content-Type-Options").first? || return false
          first.split(',', 2).first.strip.compare("nosniff", case_insensitive: true) == 0
        end

        # A `<meta http-equiv="Content-Security-Policy">` in the document head is enforced like the
        # header, which is how a static site on a host that sets no headers ships its policy.
        # CSP3 §3.3 ignores `frame-ancestors`, `report-uri` and `sandbox` in a meta policy, so they
        # are dropped before the policy is judged: it never substitutes for X-Frame-Options.
        # Asked only when no CSP header exists or the one that does is weak, so a page with a sound
        # header pays nothing extra; any other pays one literal-anchored scan of its body text.
        class_getter meta_csp_tag : Regex { Utf8.tolerant(/<meta\b[^>]*http-equiv\s*=\s*["']?content-security-policy["'\s\/>][^>]*>?/i) }
        # Minifiers take the quotes off a value of one word (`<meta content=always name=referrer>`).
        class_getter meta_content : Regex { /(?<![-\w])content\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]++))/i }

        private def meta_content(tag : String) : String?
          SecurityHeaders.meta_content.match(tag).try { |m| m[1]? || m[2]? || m[3]? }
        end

        # A tag, whose quoted values may hold others (`content="one<br>two"`).
        class_getter tag : Regex { Utf8.tolerant(/<(\/?)([a-z][\w:\-]*+)(?:[^>=]|=\s*+(?:"[^"]*+"|'[^']*+')?+)*+>?/i) }
        # The elements a head may hold. A browser starts the body at the first other one. What stands in one
        # of the second kind is no markup of the page's.
        HEAD_TAGS    = {"html", "head", "meta", "link", "base"}
        HEAD_TEXT    = {"script", "style", "noscript", "template", "title"}
        META_IGNORED = {"frame-ancestors", "report-uri", "sandbox"}

        private def meta_csps(ctx : Context) : Array(String)
          policies = [] of String
          return policies unless ctx.sieve.may?(SecurityHeaders.meta_csp_tag)
          text = ctx.body_text || return policies
          return policies unless SecurityHeaders.meta_csp_tag.matches?(text)
          # Read only once a tag matched, so a page without a meta policy pays one scan. A policy that is
          # commented out is none.
          each_head_meta(Passive.without_comments(text)) do |meta|
            tag = SecurityHeaders.meta_csp_tag.match(meta) || next
            content = meta_content(tag[0]) || next
            kept = HTML.unescape(content).split(';').reject do |directive|
              META_IGNORED.includes?(directive.strip.split(/[ \t]/, 2).first.downcase)
            end
            policy = kept.join(';')
            policies << policy unless policy.strip.empty?
          end
          policies
        end

        # The `<meta>` tags of the head, as a browser finds them.
        private def each_head_meta(text : String, & : String ->) : Nil
          at = 0
          while m = SecurityHeaders.tag.match_at_byte_index(text, at)
            at, name = m.byte_end(0), m[2].downcase
            if HEAD_TEXT.includes?(name)
              at = AsciiBytes.index_ci(text.to_slice, "</#{name}".to_slice, at) || break if m[1].empty?
            elsif !HEAD_TAGS.includes?(name)
              break if m[1].empty? # a stray `</div>` is dropped
            elsif name == "meta"
              yield m[0]
            end
          end
        end

        private def check_referrer_policy(ctx : Context, h, acc : Array(Detection)) : Nil
          present = false
          effective = nil.as(String?)
          # Referrer-Policy is a list field, so repeated lines concatenate in wire order. Iterate
          # the HeaderList directly rather than allocating get_all's intermediate Array.
          h.each do |header|
            next unless header.name.compare("Referrer-Policy", case_insensitive: true) == 0
            present = true
            header.value.scrub.downcase.split(',').each do |raw|
              token = raw.strip
              effective = token if REFERRER_POLICIES.includes?(token)
            end
          end
          effective ||= meta_referrer(ctx) unless present
          if effective.nil?
            acc << hdr(ctx, "missing_referrer_policy", "Missing or ineffective Referrer-Policy", Store::Severity::Info)
            return
          end
          # Only the effective (last recognised) fallback matters. no-referrer-when-downgrade is
          # the browser default and too common to flag without drowning signal.
          if effective == "unsafe-url"
            acc << hdr(ctx, "weak_referrer_policy", "Weak Referrer-Policy (unsafe-url)",
              Store::Severity::Low, "unsafe-url")
          end
        end

        # `<meta name="referrer">` sets the policy of a page whose answer has no such header.
        class_getter meta_referrer_tag : Regex { Utf8.tolerant(/<meta\b[^<>]*(?<![-\w])name\s*=\s*["']?referrer["'\s\/>][^<>]*>?/i) }

        private def meta_referrer(ctx : Context) : String?
          return nil unless ctx.sieve.may?(SecurityHeaders.meta_referrer_tag)
          text = ctx.body_text || return nil
          return nil unless SecurityHeaders.meta_referrer_tag.matches?(text)
          policy = nil
          Passive.without_comments(text).scan(SecurityHeaders.meta_referrer_tag) do |tag|
            value = meta_content(tag[0]).try(&.strip.downcase) || next
            policy = LEGACY_REFERRER[value]? || (value if REFERRER_POLICIES.includes?(value)) || policy
          end
          policy
        end

        # The names the first draft of the element used, which browsers still read.
        private LEGACY_REFERRER = {"never" => "no-referrer", "default" => "strict-origin-when-cross-origin",
                                   "always" => "unsafe-url", "origin-when-crossorigin" => "origin-when-cross-origin"}

        private def check_permissions_policy(ctx : Context, h, acc : Array(Detection)) : Nil
          # Prefer modern Permissions-Policy; fall back to legacy Feature-Policy.
          # Every field: repeated lines combine into one list (RFC 8941), so a `camera=*` in an
          # earlier line is still the policy.
          pp = h.get_all("Permissions-Policy")
          fp = h.get_all("Feature-Policy")
          if pp.empty? && fp.empty?
            acc << hdr(ctx, "missing_permissions_policy", "Missing Permissions-Policy", Store::Severity::Info)
            return
          end
          modern = !pp.empty?
          policy = modern ? pp.join(", ") : fp.join("; ")
          weak = modern ? weak_permissions_modern(policy) : weak_permissions_legacy(policy)
          return if weak.empty?
          # Cap evidence so a giant policy doesn't bloat the issue row.
          evidence = weak.first(5).join(", ")
          evidence = "#{evidence}, …" if weak.size > 5
          acc << hdr(ctx, "weak_permissions_policy", "Permissions-Policy allows sensitive features for all origins",
            Store::Severity::Low, evidence)
        end

        # Permissions-Policy: `feature=(allowlist), feature=*, feature=()`. A `*`, alone or anywhere in
        # the list, means every origin may use the feature. Empty `()` / `(self)` etc. are restrictive.
        private def weak_permissions_modern(policy : String) : Array(String)
          weak = [] of String
          policy.scrub.downcase.split(',').each do |segment|
            parts = segment.strip.split('=', 2)
            next unless parts.size == 2
            feature = parts[0].strip
            next unless RISKY_PERMISSIONS.includes?(feature)
            allow = parts[1].partition(';')[0].strip # `*;report-to=x`
            if allow.lchop('(').rchop(')').split.includes?("*")
              weak << feature unless weak.includes?(feature)
            end
          end
          weak
        end

        # Feature-Policy (legacy): `feature *; feature 'self'; feature 'none'`. Flag high-risk
        # features whose allowlist contains a bare `*`.
        private def weak_permissions_legacy(policy : String) : Array(String)
          weak = [] of String
          policy.scrub.downcase.split(';').each do |segment|
            toks = segment.strip.split(/\s+/).reject(&.empty?)
            next if toks.empty?
            feature = toks[0]
            next unless RISKY_PERMISSIONS.includes?(feature)
            if toks[1..].includes?("*")
              weak << feature unless weak.includes?(feature)
            end
          end
          weak
        end

        private alias CspPolicy = Hash(String, Array(String))

        # Parse a CSP into {directive => [sources]}, all lowercased. A directive repeated within
        # one policy is FIRST-wins (CSP3 "parse a serialized CSP": a duplicate directive name is
        # ignored) — mirror what the browser enforces, so `script-src 'self'; script-src
        # 'unsafe-inline'` is judged on the first, safe `script-src` (not the last).
        private def parse_csp(csp : String) : CspPolicy
          dirs = {} of String => Array(String)
          csp.split(';') do |segment|
            # CSP3 §2.2.1 ignores a non-ASCII directive in its entirety.
            next unless segment.ascii_only?
            toks = segment.downcase.split(/[ \t\r\n\f]+/, remove_empty: true)
            next if toks.empty?
            dirs[toks[0]] ||= toks[1..]
          end
          dirs
        end

        # A nonce-source or hash-source in the script context (parse_csp keeps the quotes and
        # lowercases, so the value's original case is irrelevant to this prefix test). `'nonce-'`, a
        # template with nothing filled in, is neither, and the browser ignores it.
        class_getter script_nonce_hash : Regex { /\A'(?:nonce|sha256|sha384|sha512)-[^']/ }

        # CSP source-list keywords, matched as WHOLE tokens. These used to be tested with
        # `includes?`, which fires on any source that merely CONTAINS the word: a script-src of
        # `https://unsafe-evaluation.example` read as 'unsafe-eval', and `https://cdn.x/unsafe-
        # inline.js` read as 'unsafe-inline' — both scoring a safe policy as weak_csp. parse_csp
        # splits on whitespace and downcases, so each source is already a clean lowercase token
        # and an exact compare is both correct and cheaper. The unquoted spelling is accepted
        # alongside the quoted one: browsers require the quotes, but policies in the wild omit
        # them, and a policy that means 'unsafe-eval' should be judged as one either way.
        UNSAFE_EVAL    = {"'unsafe-eval'", "unsafe-eval"}
        UNSAFE_INLINE  = {"'unsafe-inline'", "unsafe-inline"}
        STRICT_DYNAMIC = {"'strict-dynamic'", "strict-dynamic"}

        @[Flags]
        private enum ScriptCapability
          Eval
          InlineElement
          InlineHandler
          WebSource
          DataSource
        end

        # Complementary policies can each allow a different kind of script without sharing any
        # permissive path. Fold the capabilities and directive presence as each policy is
        # parsed so a large comma-separated header cannot retain a hash for every policy.
        # The last member is whether frame-ancestors restricts framing: nil when no policy has one.
        private def assess_csp(fields : Array(String)) : Assessed
          shared = ScriptCapability::All
          base_uri = resource_sources = false
          framed_ok = nil.as(Bool?)
          fields.each do |field|
            field.split(',') do |serialized|
              next if serialized.strip.empty?
              policy = parse_csp(serialized)
              shared &= weak_script_capabilities(policy) unless shared.none?
              base_uri ||= policy.has_key?("base-uri")
              resource_sources ||= loads_listed_scripts?(policy)
              if ancestors = policy["frame-ancestors"]? # an empty list is 'none'
                framed_ok = true if ancestors.none? { |s| SecurityHeaders.any_web_host.matches?(s) }
                framed_ok = false if framed_ok.nil?
              end
            end
          end
          {shared, base_uri, resource_sources, framed_ok}
        end

        private def loads_listed_scripts?(policy : CspPolicy) : Bool
          sources = policy["script-src-elem"]? || policy["script-src"]? || policy["default-src"]? || return false
          sources.any? { |source| source != "'none'" }
        end

        # The policy as sent, with what makes it weak in front: the opening of a long one, or of the
        # first of several, need not show any of it.
        private def weak_csp_evidence(policy : String, weak : ScriptCapability) : String
          why = [] of String
          why << "'unsafe-eval'" if weak.eval?
          why << "inline scripts" if weak.inline_element? || weak.inline_handler?
          why << "scripts from any host" if weak.web_source?
          why << "data: scripts" if weak.data_source?
          "allows #{why.join(" + ")} · #{policy[0, 80]}"
        end

        private def weak_script_capabilities(policy : CspPolicy) : ScriptCapability
          # An enforcing sandbox blocks scripts globally unless it explicitly allows them.
          return ScriptCapability::None if (sandbox = policy["sandbox"]?) && !sandbox.includes?("allow-scripts")
          # CSP3 §6.8.3: element and attribute directives override these fallbacks. The eval
          # check is page-wide and still uses script-src (or default-src) only.
          script = policy["script-src"]? || policy["default-src"]?
          elements = policy["script-src-elem"]? || script
          handlers = policy["script-src-attr"]? || script
          capabilities = external_script_capabilities(elements)
          capabilities |= ScriptCapability::Eval if script.nil? || script.any? { |s| UNSAFE_EVAL.includes?(s) }
          capabilities |= ScriptCapability::InlineElement if unrestricted_inline?(elements)
          capabilities |= ScriptCapability::InlineHandler if unrestricted_inline?(handlers)
          capabilities
        end

        private def unrestricted_inline?(sources : Array(String)?) : Bool
          return true unless sources
          sources.any? { |s| UNSAFE_INLINE.includes?(s) } &&
            sources.none? { |s| STRICT_DYNAMIC.includes?(s) || SecurityHeaders.script_nonce_hash.matches?(s) }
        end

        # The source expressions that admit every host, a port behind it or not.
        class_getter any_web_host : Regex { /\A(?:https?:|(?:https?:\/\/)?\*(?::(?:\d+|\*))?)\z/i }

        private def external_script_capabilities(sources : Array(String)?) : ScriptCapability
          return ScriptCapability::WebSource | ScriptCapability::DataSource unless sources
          return ScriptCapability::None if sources.any? { |s| STRICT_DYNAMIC.includes?(s) }
          # All three broad web source expressions match HTTPS. A policy that allows only data
          # URLs shares no broad external source with a policy that allows only web URLs.
          capabilities = ScriptCapability::None
          capabilities |= ScriptCapability::WebSource if sources.any? { |s| SecurityHeaders.any_web_host.matches?(s) }
          capabilities |= ScriptCapability::DataSource if sources.includes?("data:")
          capabilities
        end

        private def hdr(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String? = nil) : Detection
          Detection.new(code, Category::HEADERS, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
