require "./rule"
require "../active/look_alike" # base_domain: the site's own hosts
require "../../proxy/upstream" # split_host_port: the same-origin compare needs host AND port

module Gori
  module Probe
    module Passive
      # Cross-origin subresources loaded without Subresource Integrity (category "headers").
      # A `<script src>` / `<link rel=stylesheet href>` pointing at another origin runs that
      # origin's code with this page's privileges: whoever controls the CDN (or anyone who
      # compromises it, or a BGP/DNS hijack of it) controls the page. An `integrity=` hash makes
      # the browser refuse content that doesn't match — without it there is nothing between a
      # tampered third-party file and full execution in this origin.
      #
      # FP control, deliberately strict:
      #   * only ABSOLUTE (`https://host/…`) and protocol-relative (`//host/…`) references are
      #     considered — a relative path is same-origin by definition and needs no SRI;
      #   * only a reference whose scheme/host/port differs from the page's is flagged;
      #   * nor is a host of the page's own site (`static.acme.com` for `www.acme.com`), which the same people
      #     run. Not under a hosting suffix, where the next name is somebody else's (`a.github.io`);
      #   * only `<script src>` and `<link rel=stylesheet>`, the two subresource types browsers
      #     actually enforce `integrity` on today.
      # Evidence is the external HOST, not the URL, so one issue per host names its third
      # parties (they accumulate across flows) without dragging cache-busted paths along.
      #
      # Not reported: a stylesheet `<link>` from `fonts.googleapis.com`, whose CSS is negotiated
      # on the User-Agent, so no single hash fits every browser and an `integrity` blocks it
      # somewhere. Only that element kind, and only with no userinfo `@` in the authority: a
      # browser ends the authority at `\`, so `evil.test\@fonts.googleapis.com` loads from evil.test.
      # Still reported, on purpose: evergreen loaders such as Google Tag Manager, Stripe.js or
      # reCAPTCHA. They change in place, so pinning them is impractical, but the exposure is
      # real and the remedy is to accept it or self-host, not to stop knowing about it.
      # Known false positive: a third party that sends no CORS headers cannot be checked by
      # the browser at all; this rule cannot see the subresource's response to tell.
      class Sri < Rule
        def info : RuleInfo
          RuleInfo.new("sri", "Missing Subresource Integrity",
            "Flags cross-origin scripts and stylesheets without supported integrity metadata (supply-chain exposure).",
            Category::HEADERS)
        end

        class_getter stylesheet_token : Regex { /(?:\A|[\t\n\f\r ])stylesheet(?:[\t\n\f\r ]|\z)/i }
        # Empty or unsupported-only metadata is ignored by SRI. Do not require the digest
        # to have a correct length: recognized but mismatching hashes BLOCK the resource.
        # https://www.w3.org/TR/sri/#parse-metadata
        class_getter supported_integrity : Regex { /(?:\A|[\t\n\f\r ])sha(?:256|384|512)(?:[-?\t\n\f\r ]|\z)/ }

        MAX_HOSTS = 5 # distinct third-party hosts reported per flow

        UA_NEGOTIATED_CSS_HOST = "fonts.googleapis.com"

        # An HTML comment. `TAG` happily matches a `<script src>` INSIDE one, and a commented-out
        # third-party snippet — a disabled analytics tag, an A/B script kept "for later", a
        # provider swapped out but not deleted — is ordinary in real markup. The browser never
        # fetches it, so it is not a subresource and carries no supply-chain exposure: reporting
        # it names a third party the page does not actually load. That FP also STICKS, because
        # `missing_sri` accumulates its evidence hosts across every flow of the host group
        # (Store::ACCUMULATING_EVIDENCE_CODES), so one commented-out tag permanently joins the
        # issue's list of the site's third parties.
        #
        # Non-greedy, so nested-looking `--` inside a comment does not over-extend it. An
        # UNTERMINATED comment matches nothing and its tags stay reported — the previous
        # behaviour, and the safe direction (a lead, not a silence) when the 256 KiB body prefix
        # cut the closing `-->` off.
        class_getter comment : Regex { Utf8.tolerant(/<!--[\s\S]*?-->/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response
          return unless ctx.html?
          text = ctx.client_body_text
          return if text.nil? || text.empty?
          comments = comment_spans(text)
          hosts = [] of String
          ctx.subresource_tags.each do |(at, tag)|
            break if hosts.size >= MAX_HOSTS
            next if in_comment?(comments, at)
            next unless h = external_ref(tag, ctx)
            hosts << h unless hosts.includes?(h)
          end
          hosts.each do |h|
            acc << Detection.new("missing_sri", Category::HEADERS, ctx.host, ctx.url,
              "Cross-origin subresource without Subresource Integrity", Store::Severity::Low,
              h, ctx.fid)
          end
        end

        # Byte spans of every HTML comment in the document, in order. One `scan` for the whole
        # document rather than a per-tag backward search (which would be quadratic in the number
        # of external tags).
        #
        # NO literal prefilter, and that is measured, not assumed. The obvious
        # `return spans unless text.includes?("<!--")` guard costs 238µs on a 200 KiB document
        # while the `scan` it was meant to avoid costs 50µs — Crystal's `String#includes?` is a
        # naive byte search, where PCRE2 gets to use its start optimization on the same literal.
        # The guard made a comment-free page 4× more expensive than just asking. Same shape as
        # the `includes?`-before-`gsub` guard removed from the Match&Replace body path: do not
        # hand-roll a prefilter in front of something that already prefilters itself.
        private def comment_spans(text : String) : Array({Int32, Int32})
          spans = [] of {Int32, Int32}
          text.scan(Sri.comment) { |m| spans << {m.byte_begin(0), m.byte_end(0)} }
          spans
        end

        # Is byte offset `pos` inside one of those spans? `scan` yields non-overlapping matches
        # left to right, so the spans are ordered and disjoint: binary-search for the last one
        # starting at/before `pos` and ask whether it also ends after it.
        private def in_comment?(spans : Array({Int32, Int32}), pos : Int32) : Bool
          return false if spans.empty?
          lo = 0
          hi = spans.size
          while lo < hi
            mid = (lo + hi) // 2
            if spans[mid][0] <= pos
              lo = mid + 1
            else
              hi = mid
            end
          end
          lo > 0 && pos < spans[lo - 1][1]
        end

        # The third-party host this tag pulls a subresource from with no integrity guard; nil
        # when the tag isn't SRI-eligible, already carries `integrity`, or stays same-origin.
        private def external_ref(tag : String, ctx : Context) : String?
          link = tag.size >= 5 && tag[0, 5].compare("<link", case_insensitive: true) == 0
          url, rel, guarded = attributes(tag, link)
          return nil if guarded
          return nil if link && !Sri.stylesheet_token.matches?(rel || "")
          return nil unless url
          external_host(url, ctx, link)
        end

        private def attributes(tag : String, link : Bool) : {String?, String?, Bool}
          url_span = nil.as({Int32, Int32}?)
          rel = integrity = nil.as(String?)
          each_attribute(tag, link ? 5 : 7) do |name, start, size|
            if name_is?(name, link ? "href" : "src")
              url_span ||= {start, size}
            elsif name_is?(name, "rel")
              rel ||= tag.byte_slice(start, size)
            elsif name_is?(name, "integrity")
              integrity ||= tag.byte_slice(start, size)
              return {nil, nil, true} if Sri.supported_integrity.matches?(integrity)
            end
          end
          {url_span.try { |span| tag.byte_slice(span[0], span[1]) }, rel, false}
        end

        # Consume complete attributes, including unknown ones: src=/integrity= inside a quoted
        # title is text. The caller keeps the first duplicate, including boolean/empty values.
        # Byte offsets keep Unicode labels linear. Only the three relevant values are copied;
        # regex MatchData per attribute plus a per-tag Hash tripled protected-tag scan cost.
        private def each_attribute(tag : String, pos : Int32, & : Bytes, Int32, Int32 ->) : Nil
          bytes = tag.to_slice
          while pos < bytes.size
            if space?(bytes[pos]) || bytes[pos] == '/'.ord || bytes[pos] == '>'.ord
              pos += 1
              next
            end
            start = pos
            while pos < bytes.size && !name_end?(bytes[pos])
              pos += 1
            end
            name = bytes[start, pos - start]
            pos += 1 if pos == start # malformed '=': consume it to guarantee progress (P7)
            pos = skip_space(bytes, pos)
            pos, value_start, size = attribute_value(bytes, pos)
            yield name, value_start, size
          end
        end

        private def name_is?(name : Bytes, expected : String) : Bool
          return false unless name.size == expected.bytesize
          name.each_with_index do |byte, i|
            return false unless (byte | 32) == expected.to_unsafe[i]
          end
          true
        end

        private def name_end?(byte : UInt8) : Bool
          space?(byte) || byte == '='.ord || byte == '/'.ord || byte == '>'.ord
        end

        private def space?(byte : UInt8) : Bool
          byte == 32 || byte == 9 || byte == 10 || byte == 12 || byte == 13
        end

        private def skip_space(bytes : Bytes, pos : Int32) : Int32
          while pos < bytes.size && space?(bytes[pos])
            pos += 1
          end
          pos
        end

        private def attribute_value(bytes : Bytes, pos : Int32) : {Int32, Int32, Int32}
          return {pos, pos, 0} unless pos < bytes.size && bytes[pos] == '='.ord
          pos += 1
          pos = skip_space(bytes, pos)
          return {pos, pos, 0} if pos >= bytes.size
          quote = bytes[pos]
          if quote == '"'.ord || quote == '\''.ord
            start = pos + 1
            pos = start
            while pos < bytes.size && bytes[pos] != quote
              pos += 1
            end
            {pos + 1, start, pos - start}
          else
            start = pos
            while pos < bytes.size && !space?(bytes[pos]) && bytes[pos] != '>'.ord
              pos += 1
            end
            {pos, start, pos - start}
          end
        end

        # The reference's host when it is absolute/protocol-relative AND its origin differs
        # from the page's; nil otherwise (relative path, `data:`/`blob:`/`javascript:`, or the
        # page's own origin).
        private def external_host(url : String, ctx : Context, link : Bool) : String?
          rest = url.lstrip
          # A protocol-relative reference is fetched over the PAGE's scheme, so that is the
          # scheme its omitted port defaults from.
          scheme = ctx.scheme.downcase
          if rest.starts_with?("//")
            rest = rest[2..]
          elsif (i = rest.index("://")) && i > 0 && scheme_http?(rest[0, i])
            scheme = rest[0, i].downcase
            rest = rest[(i + 3)..]
          else
            return nil
          end
          # Authority ends at the first path/query/fragment delimiter; drop any userinfo.
          authority = rest.split(/[\/?#]/, 2)[0]
          userinfo = authority.includes?('@')
          authority = authority.split('@', 2)[1] if userinfo
          host = authority.downcase.strip
          return nil if no_host?(host) || loopback?(host)
          # Compare {host, port} against the flow's, and only both together are right. The host
          # has to be split out because `FlowRow#host` never carries a port (host/port are
          # separate columns), so a `host:port` reference compared whole never matched and a
          # page served on `:8443` named its OWN scripts as third parties. But the port must
          # then be COMPARED, not dropped: port is part of the origin tuple, so
          # `acme.test:8443` on a page from `acme.test:443` is another origin's code and needs
          # a hash exactly as a CDN does — dropping it trades that false positive for a false
          # negative, the worse half of the trade in a scanner. An omitted port defaults from
          # the reference's OWN scheme. Scheme itself also matters when both origins explicitly
          # name the same port (cf. `Cors#cross_origin?`, which compares all three).
          # `split_host_port` is the same helper that produced `row.host`, so it strips IPv6
          # brackets and refuses to split an unbracketed v6 literal on its address colons. The
          # port stays in the evidence string; only the comparison parses it out. Scheme is
          # also part of the tuple even when BOTH schemes explicitly name the same port.
          bare, port = Proxy::Upstream.split_host_port(host, scheme == "https" ? 443 : 80)
          return nil if {scheme, bare, port} == {ctx.scheme.downcase, ctx.host.downcase, ctx.row.port}
          return nil if ua_negotiated_css?(link, userinfo, bare) || own_site?(bare, ctx.host.downcase)
          safe_host(host)
        end

        # `"https://"+cdn+"/a.js"` in a script that writes the tag, `https://{{host}}/` in a template.
        private def no_host?(host : String) : Bool
          host.empty? || host.matches?(/['"`${}()+<>\s]/)
        end

        # A development server's leftover (`http://localhost:35729/livereload.js`), no third party's code.
        private def loopback?(host : String) : Bool
          name = host.starts_with?("[::1]") ? "[::1]" : host.split(':', 2)[0]
          name.in?("localhost", "127.0.0.1", "[::1]")
        end

        # Another host under the page's own registrable domain. The page's own host on another port or
        # scheme is not one: that is another service of one machine, and it stays reported.
        private def own_site?(host : String, own : String) : Bool
          return false if host == own || Socket::IPAddress.valid?(host) || Socket::IPAddress.valid?(own)
          base = Active::LookAlike.base_domain(own)
          base.includes?('.') && base == Active::LookAlike.base_domain(host) &&
            SHARED_HOSTING.none? { |suffix| own == suffix || own.ends_with?(".#{suffix}") }
        end

        # Hosting suffixes with a tenant under each name, besides `Scope::BYPASS_SHARED_HOSTING`.
        SHARED_HOSTING = Scope::BYPASS_SHARED_HOSTING + %w[azurefd.net akamaized.net fastly.net b-cdn.net
          wordpress.com myshopify.com wixsite.com webflow.io surge.sh glitch.me repl.co replit.app
          readthedocs.io gitbook.io notion.site github.dev githubusercontent.com googleusercontent.com
          windows.net railway.app force.com zendesk.com squarespace.com tistory.com]

        # A stylesheet `<link>` from the Google Fonts host, read with no userinfo in the way.
        private def ua_negotiated_css?(link : Bool, userinfo : Bool, bare : String) : Bool
          link && !userinfo && bare == UA_NEGOTIATED_CSS_HOST
        end

        private def scheme_http?(scheme : String) : Bool
          s = scheme.downcase
          s == "http" || s == "https"
        end

        # The host is server-controlled markup landing in stored evidence + the TUI: keep the
        # characters a hostname (or host:port) can legitimately contain, and cap the length.
        private def safe_host(host : String) : String?
          cleaned = host.scrub.gsub(/[^a-z0-9._\-:\[\]]/, "")
          return nil if cleaned.empty?
          cleaned.size > 64 ? cleaned[0, 64] : cleaned
        end
      end
    end
  end
end
