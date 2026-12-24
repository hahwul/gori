require "../utf8"

module Gori::Discover
  # Link extraction from a response body — the spider's discovery source. Net-new (the
  # repo's links.cr is unrelated; it resolves DB entity_links). A single bounded pass of
  # regexes over the DECODED body; no JS execution (matches ZAP's default spider — AJAX/SPA
  # links are a documented FN). The caller (engine worker) decides which extractor to run
  # from the response content-type / task source.
  module Extract
    MAX_SCAN = 2 * 1024 * 1024 # cap the scanned body so a hostile 1 GB page can't stall a worker

    # Ceiling on what ONE body may contribute to the frontier. Every entry costs the
    # ORCHESTRATOR fiber — the same fiber that dispatches every job — a `Url.resolve`, a
    # `Url.parse`, a `visit_key` and a `template_key` in `consider_link`, so a body full of
    # distinct path literals (a generated bundle as easily as a hostile one) must not be able
    # to buy unbounded orchestrator time. `Engine::MAX_SEEN` bounds the same bookkeeping
    # globally; this bounds what a single response can spend, before it is ever queued.
    MAX_LINKS = 4096

    # href / src / action attributes (quoted or bare). `<meta refresh>` is `META_TAG` below.
    #
    # The alternation is deliberately UNANCHORED (no `\b`), which is why `data-src`,
    # `data-href` and `formaction` are already covered by `src`/`href`/`action` — only the
    # attributes whose name shares no suffix with those three need naming. `srcset` is
    # deliberately NOT matched: its value is a comma-separated `url 1x, url 2x` descriptor
    # list, not one URL, so capturing it whole would hand `Url.resolve` a string it would
    # percent-encode into a URL nobody serves.
    ATTR = /(?:href|src|action|poster|data-(?:url|uri|endpoint|api))\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i

    # A `<meta>` start tag's attribute run, read by `meta_refresh`. Attributes are an unordered
    # set, so this only finds the TAG — one regex naming `http-equiv` before `content` missed
    # `<meta content="0;url=/next" http-equiv="refresh">`, and its URL class stopped at either
    # quote, which dropped the quoted relative `content="0; url='next'"` a browser follows (#1182).
    # Linear: the run is consumed by its own match, so an unclosed tag cannot be rescanned.
    META_TAG = /<meta\b([^>]*)/i

    # One `name=value` attribute inside a tag's run, the value in any of its three spellings.
    # A quoted value is consumed whole, so a `content=` written inside another attribute's value
    # is never read as an attribute of its own. `{1,64}` bounds the name: an unclosed quote makes
    # every start position in the name before it scan to the end of the run, so an unbounded
    # name turned one long hostile tag into a quadratic scan.
    TAG_ATTR = /([^\s"'>\/=]{1,64})\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/

    # Cheap proof a meta tag cannot be a refresh: it has to NAME `http-equiv`. The name, not the
    # `refresh` value, because a value may be spelled with character references and a name may not.
    HTTP_EQUIV = /http-equiv/i

    LOC = /<loc>\s*([^<\s]+)\s*<\/loc>/i

    # An endpoint literal in NON-markup text: an absolute http(s) URL, or a root-relative path
    # opening a quoted string. Two branches in one pass because the two shapes interleave
    # freely in the bodies this runs over.
    #
    # The path branch requires the quote, and that single character is what keeps the false
    # positives down: a JS regex literal (`/foo/g`), a MIME type (`application/json`), a date
    # (`2026/07/19`) and a division all fail it, while `fetch("/api/v2/cart")`,
    # `{"href":"/account"}` and `` `/api/users/${id}` `` all match. The last one stops at `$`
    # and yields the DIRECTORY `/api/users/`, which is exactly what the brute-forcer wants
    # from an interpolated route.
    #
    # The closing quote is NOT required — an interpolated or concatenated path has none, and
    # the character class already terminates the run. `{1,256}` bounds it: a path longer than
    # that is not a path.
    #
    # The URL branch is bounded for the same reason and needs it MORE, because its class ends
    # at whitespace and quotes and at nothing else. `+` meant one un-quoted `http://` in a
    # minified bundle could run to the end of the scanned body, and `MAX_SCAN` is 2 MiB: that
    # one "URL" then went through `Url.resolve`, `URI.parse`, `visit_key` and `template_key`
    # and was held in `@seen` for the rest of the run. `{3,2048}` is far past any URL a server
    # will route (nginx defaults to 8 KB for the whole request line, IIS to 2 KB for the path)
    # and turns an unbounded run into a truncated one, which is a candidate that simply 404s.
    ENDPOINT = /https?:\/\/[^\s"'`<>\\,;)\]}]{3,2048}|["'`](\/[A-Za-z0-9_\-.~%\/]{1,256})/i

    # The five names XML predefines, which is also the complete named set a sitemap `<loc>`
    # may legally carry. Nothing wider is needed here: see `decode_refs`.
    NAMED_REFS = {"amp" => '&', "lt" => '<', "gt" => '>', "quot" => '"', "apos" => '\''}

    # Longest `&`…`;` span this can decode — `&#x10FFFF;` and `&#1114111;` are both 9.
    REF_MAX = 10

    # Character references in a value the markup DECLARED as a URL, resolved to the characters
    # they denote.
    #
    # `<a href="/list?page=2&amp;sort=name">` links to `/list?page=2&sort=name`. The `&amp;` is
    # the attribute's SERIALIZATION, not part of the URL, so keeping it is not byte-preservation
    # (P7 is about the operator's bytes; this is the page's own escaping) — it is a misread. The
    # origin then sees a parameter named `amp;sort`, answers whatever it answers with `sort`
    # absent, and the page that was actually linked is never crawled. Server-side templating
    # escapes `&` in an href as a matter of course, so this is the ordinary shape of any linked
    # URL carrying two query parameters.
    #
    # The numeric forms fail worse than wrong, they TRUNCATE: `&#38;` reaches `Url.resolve` with
    # a live `#` in it, which is the fragment delimiter, so `?id=6&#38;view=full` is cut to
    # `?id=6` and the entire query tail is lost before any gate or key sees it.
    #
    # Applied at EXTRACTION and to DECLARED values only — `href`/`src`/`action`, `<meta
    # refresh>`, `<base href>`, sitemap `<loc>` — because those are the values whose escaping is
    # defined. The endpoint pass reads TEXT, not markup: a path inside a `<script>` is character
    # data where `&amp;` means those five characters, and robots.txt is not markup at all.
    #
    # A decoded CR or LF changes nothing downstream on purpose. It reaches `Headers.safe_url?`
    # and `Sender#fetch` like a raw one and is REFUSED there, which is the disposition #390
    # settled — decoding cannot manufacture a request, only a refusal.
    #
    # SEMICOLON-TERMINATED ONLY, and only the five predefined names. HTML5 decodes a named
    # reference missing its `;` in text but explicitly does NOT in an attribute value when the
    # next character is `=` or alphanumeric, and that rule exists precisely so legacy query
    # strings keep working — which is what this runs over. `?a=1&amp=2` and `?x=1&ampersand=y`
    # have to survive unchanged. `HTML.unescape` implements the text rule and rewrites both
    # (the second to `&ersand=y`), so the stdlib is not the tool here; restricting to the
    # unambiguous `;`-terminated spelling is.
    def self.decode_refs(s : String) : String
      return s unless decodable?(s)
      amp = s.byte_index('&')
      String.build(s.bytesize) do |io|
        pos = 0
        while at = amp
          if ref = reference_at(s, at)
            ch, semi = ref
            io.write(s.to_slice[pos, at - pos])
            io << ch
            pos = semi + 1
          else
            io.write(s.to_slice[pos, at + 1 - pos]) # the `&` opens nothing — copy it through
            pos = at + 1
          end
          amp = s.byte_index('&', pos)
        end
        io.write(s.to_slice[pos..])
      end
    end

    # Is there anything here to decode? `s` itself is returned for every value that carries no
    # reference — which includes the ordinary `?a=1&b=2`, where the `&` opens nothing — so scan
    # before building, the way `Url.needs_encoding?` does beside the encoder for the same
    # reason. Every `&` is examined here and only a subset is in the builder, so a negative
    # from this is a negative there.
    private def self.decodable?(s : String) : Bool
      at = s.byte_index('&')
      while at
        return true if reference_at(s, at)
        at = s.byte_index('&', at + 1)
      end
      false
    end

    # The reference opened by the `&` at byte `at`, as {its character, the byte index of its
    # `;`}, or nil. The `;` is looked for within REF_MAX bytes only, and by byte offset: an
    # unbounded `index(';')` per `&` rescanned the rest of the value every time, so a page of
    # `&&&…` (or any non-ASCII text, where a char offset walks from the start) took minutes
    # on the single scheduler. Every reference spelling is ASCII, so bytes and chars agree here.
    private def self.reference_at(s : String, at : Int32) : {Char, Int32}?
      bytes = s.to_slice
      stop = {at + REF_MAX, bytes.size - 1}.min
      semi = ((at + 1)..stop).find { |i| bytes[i] == ';'.ord }
      return nil unless semi
      ch = reference(String.new(bytes[at + 1, semi - at - 1]))
      ch ? {ch, semi} : nil
    end

    # The character `name` (the run between `&` and `;`) denotes, or nil when it denotes
    # nothing this decodes. A codepoint outside Unicode, a lone surrogate and NUL all answer
    # nil rather than a replacement character: the reference is then copied through verbatim,
    # which is the same outcome an unknown name gets.
    private def self.reference(name : String) : Char?
      return nil if name.empty?
      return NAMED_REFS[name]? unless name.starts_with?('#')
      digits = name[1..]
      hex = digits.starts_with?('x') || digits.starts_with?('X')
      digits = digits[1..] if hex
      # Digits only: `to_i?` also takes a sign and surrounding whitespace, so `&#x+41;` and
      # `&# 65;` decoded to `A` where a browser leaves them literal.
      return nil unless !digits.empty? && digits.each_char.all? { |c| hex ? c.hex? : c.ascii_number? }
      cp = hex ? digits.to_i?(16) : digits.to_i?
      return nil unless cp && 0 < cp <= Char::MAX_CODEPOINT
      return nil if 0xd800 <= cp <= 0xdfff
      cp.unsafe_chr
    end

    # One extracted URL string, plus HOW the document yielded it.
    #
    # `declared` is true when the markup NAMED it as a link — an `href`/`src`/`action` attribute
    # or a `<meta refresh>` — and false when the endpoint pass recovered it from a quoted string
    # in the body's text. The distinction is invisible in the URL itself and cannot be recovered
    # downstream, which is why it rides along from here.
    #
    # It exists because the two justify very different spending. A declared link is the target's
    # own statement that a resource is there; an inferred one is a pattern match on text that
    # merely LOOKS like a path, and a locale key, an asset manifest entry or a vendor bundle's
    # internals all look exactly like one. `Engine#consider_link` seeds a brute-force sweep of a
    # link's whole DIRECTORY — hundreds of requests — and doing that on faith for an inferred
    # literal is how a bundle of i18n namespaces turns one response into tens of thousands of
    # requests that find nothing. See `Engine#confirm_bruteforce_dir`.
    record Found, href : String, declared : Bool

    # The document's own base URI (HTML 4.2.3), which RFC 3986 5.1.1 ranks above the
    # document's URL. A page that declares one resolves EVERY relative href against it, so a
    # spider that ignores it spends its requests on paths the target never serves: the stock
    # SPA `<base href="/">` on a page under `/docs/` sends every relative link exactly one
    # directory too deep, and the real endpoints are never derived from that page at all.
    # A wrong answer, not a policy choice, unlike the AJAX/SPA false negatives above.
    #
    # `[^>]` cannot cross a `>`, so a `<base target="_blank">` carrying no href falls through
    # to the next candidate instead of shadowing it; `[\s"']` before `href` is what keeps
    # `data-href` (whose `-` supplies a `\b`) from reading as one. `{0,256}` bounds the
    # attribute run for the same reason every scan in this file is bounded: unbounded, each
    # `<base` in a body with no closing `>` backtracks across the whole 2 MiB of MAX_SCAN.
    BASE = /<base\b[^>]{0,256}[\s"']href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i

    # Cheap proof that BASE cannot match — a strict prefix of it, so a negative here is a
    # negative there. Almost every body a crawl reads has no `<base` at all, and this is what
    # keeps the region walk below off that path entirely.
    BASE_OPEN = /<base/i

    # The tokens the head walk cares about, in ONE pass: a comment open/close, a raw-text
    # element's open/close (whose contents are character data, not markup), and the two places
    # the head ends. Group 1 is a raw-text element's name on the open, group 2 on the close, so
    # a `</script>` cannot close a `<title>`.
    HEAD_TOKEN = /<!--|-->|<(script|style|textarea|title)\b|<\/(script|style|textarea|title)\s*>|<body\b|<\/head\b/i

    # The longest `<base href>` read. Every relative link on the page is resolved against it, so
    # its length is multiplied by up to MAX_LINKS: a 200 KB one held the crawl for 19 s.
    MAX_BASE = 2048

    # The document's own `<base href>`, or nil. "" is one longer than MAX_BASE: declared, and
    # resolving to nothing, so a caller falls back to the page's own URL as for any unusable base.
    #
    # FIRST match only: HTML 4.2.3 ignores every `<base href>` after the first one — including
    # a first one with an empty value, which is why `presence`'s nil ends the search rather
    # than continuing it.
    #
    # Scanned only where a `<base>` can actually BE: inside the head, and outside a comment or
    # a raw-text element. `BASE` on the raw body knew none of that, and unlike the `ATTR` pass
    # beside it a wrong answer here is not one junk candidate — `Engine#expand_links` uses this
    # to resolve EVERY relative href on the page, so a commented-out `<base href="/old/">` left
    # in a template (which is as common as templates are) sent the whole crawl one directory
    # sideways: `/old/`, `/old/page1`, `/old/?page=2` requested, and the `/page1` that actually
    # answers 200 never requested at all. The commit that added `<base>` support introduced
    # exactly the false-negative class it was written to close.
    def self.base_href(body : Bytes) : String?
      base_href(scan_text(body))
    end

    # The String half, so a caller that already has the scanned text (and a spec) can skip
    # rebuilding it.
    def self.base_href(text : String) : String?
      return nil unless text.matches?(BASE_OPEN)
      cut, masked = head_bounds(text)
      found = nil.as(String?)
      text.scan(BASE) do |m|
        at = m.byte_begin(0)
        break if at >= cut                                 # past </head> or into <body>
        next if masked.any? { |(a, b)| at >= a && at < b } # inside a comment / <script> / <title>
        found = (m[1]? || m[2]? || m[3]?).presence.try { |v| v.bytesize > MAX_BASE ? "" : decode_refs(v) }
        break
      end
      found
    end

    # {where the head ends, the spans inside it that are not markup}.
    #
    # One `HEAD_TOKEN` pass with a two-state machine (in a comment / in a raw-text element), so
    # the nesting rules that matter fall out rather than being restated: a `</head>` written
    # inside a comment does not end the head, a `<script>` written inside a comment is not a
    # script, and a `-->` inside a script is just text. An UNCLOSED comment or raw-text element
    # masks everything to the end of what was scanned, which is what a browser does with it too.
    #
    # Every offset is a BYTE offset (`byte_begin`), compared only with `base_href`'s, also
    # bytes: `MatchData#begin` is a char index that re-walks a non-ASCII page from its start
    # per token, which made a 256 KB page of comments cost seconds (P6).
    private def self.head_bounds(text : String) : {Int32, Array({Int32, Int32})}
      masked = [] of {Int32, Int32}
      cut = text.bytesize
      open_at = nil.as(Int32?)  # where the current non-markup span started
      raw_tag = nil.as(String?) # the raw-text element we are inside, if any
      in_comment = false
      text.scan(HEAD_TOKEN) do |m|
        tok = m[0]
        at = m.byte_begin(0)
        if in_comment
          next unless tok == "-->"
          in_comment = false
          masked << {open_at || at, at + tok.bytesize}
          open_at = nil
        elsif tag = raw_tag
          close = m[2]?
          next unless close && close.downcase == tag
          raw_tag = nil
          masked << {open_at || at, at + tok.bytesize}
          open_at = nil
        elsif tok == "<!--"
          in_comment = true
          open_at = at
        elsif opened = m[1]?
          raw_tag = opened.downcase
          open_at = at
        elsif m[2]? || tok == "-->"
          # An ORPHAN closer: `</script>` with no `<script>` still open, or a stray `-->` with
          # no comment open. A browser drops these on the floor, and so must this walk — the
          # `else` below is for `<body` / `</head` ONLY.
          #
          # Falling through to it instead ended the head at the orphan, which is a real page
          # shape and not a hypothetical one: a template engine emitting a closing tag whose
          # opener sat in a conditional branch that did not render, a head partial included on
          # its own so its `</title>` arrives before anything opened one, a CMS field pasted
          # into the head with a closer left in it. Every one of those cut the head short at
          # the orphan, and a `<base href>` written after the cut is then refused by
          # `base_href`'s `break if at >= cut` — so `Engine#expand_links` resolves the whole
          # page against the wrong base and the crawl walks off into a directory that answers
          # nothing. That is the same false-negative class the region walk was added to close,
          # reappearing from the other side: the comment-aware version stopped believing a
          # `<base>` that was not really there, and this stopped believing one that was.
          next
        else # <body / </head — real markup, so this is where the head ends
          cut = at
          break
        end
      end
      masked << {open_at.not_nil!, text.bytesize} if open_at
      {cut, masked}
    end

    # The URL a `<meta http-equiv="refresh" content="…">` names, from its tag's attribute run, or
    # nil when the tag is not a refresh or its content names no URL. Attribute order is not
    # significant, and the FIRST of a repeated attribute is the one HTML keeps. The content is
    # the `Refresh` header's value grammar, so the header's parser reads it (`refresh_url`) —
    # after its character references are resolved, which is the attribute's own escaping.
    private def self.meta_refresh(attrs : String) : String?
      return nil unless attrs.matches?(HTTP_EQUIV)
      equiv = nil.as(String?)
      content = nil.as(String?)
      attrs.scan(TAG_ATTR) do |m|
        value = m[2]? || m[3]? || m[4]? || ""
        name = m[1]
        if equiv.nil? && name.compare("http-equiv", case_insensitive: true) == 0
          equiv = value
        elsif content.nil? && name.compare("content", case_insensitive: true) == 0
          content = value
        end
      end
      return nil unless equiv && content
      return nil unless decode_refs(equiv).strip.compare("refresh", case_insensitive: true) == 0
      refresh_url(decode_refs(content))
    end

    # A captured attribute value ready to become a candidate: references resolved, empty
    # rejected, and not already `seen`.
    private def self.declared(v : String?, seen : Set(String)) : String?
      return nil unless v && !v.empty?
      d = decode_refs(v)
      d.empty? || !seen.add?(d) ? nil : d
    end

    # The two things `Engine#extract_links` needs from EVERY html-like body: its links, and
    # the `<base href>` those links resolve against — from ONE pass over the body's text.
    #
    # Asked separately they built that text twice, and `scan_text` is not cheap: a
    # `String.new` copy of up to MAX_SCAN bytes plus a `valid_encoding?` walk of the result.
    # Measured on a 1 MB page, the duplicate `base_href(body)` cost 1.26ms of which 443µs was
    # rebuilding a String the caller had just discarded — against 6.7ms for the extraction it
    # accompanies, so a sixth of the crawl's per-page CPU was spent on a copy.
    def self.from_html_with_base(body : Bytes) : {Array(Found), String?}
      text = scan_text(body)
      {from_html(text), base_href(text)}
    end

    def self.from_html(body : Bytes) : Array(Found)
      from_html(scan_text(body))
    end

    # The String half, for a caller that already holds the scanned text (`from_html_with_base`,
    # and a spec) — the same split `base_href` carries beside it, for the same reason.
    def self.from_html(text : String) : Array(Found)
      # `acc`, not `out`: `out` is a Crystal keyword in ARGUMENT position, so a local named
      # that cannot be passed to `endpoints` below (it parses as an out-parameter).
      acc = [] of Found
      seen = Set(String).new
      text.scan(ATTR) do |m|
        break if acc.size >= MAX_LINKS
        if v = declared(m[1]? || m[2]? || m[3]?, seen)
          acc << Found.new(v, true)
        end
      end
      text.scan(META_TAG) do |m|
        # The cap is per BODY, not per pass — this loop appends to the same `acc` the one above
        # filled, so without the guard a page could leave here over MAX_LINKS and hand the
        # orchestrator the excess anyway.
        break if acc.size >= MAX_LINKS
        if (v = meta_refresh(m[1])) && seen.add?(v)
          acc << Found.new(v, true)
        end
      end
      # Inline <script> — where a single-page app keeps the endpoints no attribute names, and
      # where a server-rendered page keeps its bootstrap JSON. Run over the WHOLE body rather
      # than over extracted <script> blocks: the pass is one regex either way, finding the
      # blocks is a second one, and anything it re-finds in an attribute is already `seen`.
      #
      # `seen` being shared is also what fixes the PRECEDENCE: a URL that appears both as an
      # `href` and inside a script is added by the attribute pass first and keeps `declared`,
      # rather than the weaker classification winning by arriving second.
      endpoints(text, acc, seen)
      acc
    end

    # Endpoint literals from a body that is neither markup nor a sitemap: a script bundle, a
    # JSON document (every `.well-known/` one is), a `.map`, a plain-text policy file.
    #
    # These used to yield NOTHING. The spider follows `<script src>` like any other link,
    # fetched the bundle, and then dropped every endpoint in it on the floor because the
    # content type was not html-like — the largest false-negative class there is on anything
    # SPA-shaped, since an API route reachable only from JS is by construction unlinked and
    # therefore invisible to both halves of the engine.
    #
    # Content-type-blind on purpose: the two shapes it looks for are spelled identically in
    # JS, JSON, YAML, XML and plain text, so the caller only has to decide whether the bytes
    # are text at all (`Engine#text_like?`).
    #
    # Returns bare strings rather than `Found`: a body that is not markup declares no links at
    # all, so every result here is inferred by construction and the caller tags them as one.
    def self.from_text(body : Bytes) : Array(String)
      acc = [] of Found
      endpoints(scan_text(body), acc, Set(String).new)
      acc.map(&.href)
    end

    # Appends every distinct ENDPOINT match to `acc`, always as INFERRED — this pass reads text,
    # not markup, so nothing it finds was declared as a link. `seen` is shared with the caller so
    # an href already captured by ATTR is not re-added when the same string appears in an inline
    # script.
    private def self.endpoints(text : String, acc : Array(Found), seen : Set(String)) : Nil
      return if acc.size >= MAX_LINKS
      each_endpoint(text) do |v, _, _|
        break if acc.size >= MAX_LINKS
        acc << Found.new(v, false) if seen.add?(v)
      end
    end

    # Every ENDPOINT match in `text`, in order, with WHERE it sits: the value, the byte offset
    # of the match's first byte (the opening quote of a path, the `h` of a URL) and the byte
    # offset just past it. Neither deduplicated nor capped — both are the caller's policy, and
    # the two callers want different ones (the crawl keeps the first spelling of a string;
    # `JsRefs` keeps the occurrence in CODE over one in a comment).
    #
    # The one home of the regex's reading, so the passive JS reference scan (#1243) cannot come
    # to disagree with the crawl about what an endpoint literal is. Byte offsets rather than
    # `MatchData#begin`'s char index: on a non-ASCII body a char index costs a walk from the
    # start of the string to convert, which over 4096 matches in a 2 MiB bundle is quadratic.
    def self.each_endpoint(text : String, & : String, Int32, Int32 ->) : Nil
      text.scan(ENDPOINT) do |m|
        # Group 1 is the path branch's capture; on the URL branch it is nil and the whole
        # match IS the URL.
        v = m[1]? || m[0]
        yield v, m.byte_begin(0), m.byte_end(0) unless v.empty?
      end
    end

    # robots.txt Disallow/Allow/Sitemap values → candidate paths (a bare "/" is not useful).
    def self.from_robots(body : Bytes) : Array(String)
      out = [] of String
      scan_text(body).each_line do |line|
        l = line.strip
        next if l.empty? || l.starts_with?('#')
        low = l.downcase
        next unless low.starts_with?("disallow:") || low.starts_with?("allow:") || low.starts_with?("sitemap:")
        val = l.partition(':')[2].strip
        # a Disallow may carry a trailing comment or a glob; take the token up to whitespace/*.
        val = val.split(/[\s*]/).first? || ""
        out << val unless val.empty? || val == "/"
      end
      out
    end

    # sitemap.xml <loc> URLs. Handles both a <urlset> (page URLs) and a <sitemapindex>
    # (child-sitemap URLs) — both use <loc>, so index recursion falls out for free.
    def self.from_sitemap(body : Bytes) : Array(String)
      out = [] of String
      scan_text(body).scan(LOC) do |m|
        v = m[1]?
        # `<loc>` is XML text, where `&` MUST be escaped — sitemaps.org states the rule and
        # gives `&amp;` as its example — so a sitemap URL carrying two query parameters always
        # arrives escaped. Undoing that is reading the document, not rewriting it.
        next unless v && !v.empty?
        v = decode_refs(v)
        out << v unless v.empty?
      end
      out
    end

    # ── links a response declares in its HEAD, not its body ─────────────────────────────
    #
    # Every extractor above reads BYTES the origin sent as content. These read the fields it
    # sent ABOUT that content, and they are a discovery source the body cannot substitute
    # for: an API that paginates with `Link: <…>; rel="next"` names its next page nowhere
    # else, a `Content-Location` names the canonical spelling of a resource reached under
    # another, and a `Set-Cookie` scoped to `Path=/admin` is the application stating where it
    # is mounted — on a 404, on a redirect, on any response at all.
    #
    # Kept here as pure String → String functions rather than taking a header collection, so
    # this file stays free of a `Proxy::Codec` require; `Engine#header_links` walks the
    # HeaderList and calls these.

    # An RFC 8288 `Link` field carries one or more `<uri-reference>; param=…` members. Only
    # the angle-bracketed target is a URL — the parameters are metadata, and `rel`'s value is
    # a relation type, not a link — so this returns the bracketed runs and nothing else. `>`
    # cannot appear inside a URI, so the non-greedy class cannot run past its own member.
    LINK_TARGET = /<([^<>]*)>/

    # The three header readers below hand a wire value to PCRE, which RAISES on invalid UTF-8
    # (a Latin-1 cookie) — and the raise cost the whole page, body links included. Scrubbed
    # the way the body already is (`Utf8.text`).
    def self.from_link_header(value : String) : Array(String)
      out = [] of String
      Gori::Utf8.subject(value).scan(LINK_TARGET) do |m|
        v = m[1]?.try(&.strip)
        out << v if v && !v.empty?
      end
      out
    end

    # The header spelling of `<meta http-equiv="refresh">`: `Refresh: 5; url=/somewhere`.
    # Same value grammar, so the same tolerance — optional quotes, delay first, `url=`
    # case-insensitive.
    REFRESH_URL = /url\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s;]+))/i

    def self.refresh_url(value : String) : String?
      return nil unless m = Gori::Utf8.subject(value).match(REFRESH_URL)
      (m[1]? || m[2]? || m[3]?).presence
    end

    # The `Path` attribute of one `Set-Cookie` field, when it names something narrower than
    # the origin. `Path=/` is the default and says nothing, so it answers nil — the point of
    # asking is a cookie the application scoped to the subtree it actually lives under.
    #
    # RFC 6265 §5.2.4 takes the LAST `Path` attribute and treats a value not starting with
    # `/` as the default path, which is the same nil answer here.
    COOKIE_PATH = /;\s*path\s*=\s*([^;]*)/i

    def self.cookie_path(value : String) : String?
      last = nil.as(String?)
      Gori::Utf8.subject(value).scan(COOKIE_PATH) { |m| last = m[1]?.try(&.strip) }
      return nil unless last && last.starts_with?('/') && last != "/"
      last
    end

    SNIFF_MAX    = 8192 # a sitemap's root element sits at the top; no need to read further
    SITEMAP_ROOT = /<(?:urlset|sitemapindex|loc)\b/i

    # The three root-element names SITEMAP_ROOT can open with, lowercased. A match REQUIRES one
    # of these right after a `<`, so their absence is proof the regex cannot match — which is
    # what makes the byte prefilter below exact rather than approximate.
    SITEMAP_TAGS = {"urlset".to_slice, "sitemapindex".to_slice, "loc".to_slice}

    # Does this body look like an XML sitemap? Lets the engine pick the sitemap parser from
    # the RESPONSE rather than from how the URL was found — so a sitemap served off the
    # well-known /sitemap.xml path (a robots.txt `Sitemap:` URL, or a <sitemapindex> child)
    # still gets its <loc> URLs extracted instead of being wrongly parsed as HTML/robots.
    #
    # `Engine#extract_links` asks this of EVERY response body before it looks at the content
    # type, deliberately — a sitemap served under a wrong type still has to parse. That made it
    # the one extractor a crawl pays for on bodies it then does nothing with, and the bill was
    # not small: `text` builds a String of the whole sniff window, and on a body that is not
    # valid UTF-8 — an image, a font, an archive, which the `text_like?` comment notes are the
    # COMMON case for a spider — `scrub` then rebuilds it again with a 3-byte replacement per
    # bad byte. Measured on a 120 KB binary: 52µs and 32 KB of garbage, per response, to answer
    # "no".
    #
    # So the String is now built only for a body that could actually match. `sitemap_prefix?`
    # is a STRICT SUPERSET of the regex — same literals, minus the `\b` — so a negative from it
    # is a negative from `SITEMAP_ROOT`, and a positive falls through to the regex for the real
    # answer. That keeps the Unicode-aware `\b` (PCRE2 reads `<locé` as no match) exactly where
    # it was instead of being restated per byte, which is the half of this predicate a byte
    # scan has no business deciding.
    def self.sitemap_body?(body : Bytes) : Bool
      slice = body.size > SNIFF_MAX ? body[0, SNIFF_MAX] : body
      return false unless sitemap_prefix?(slice)
      text(slice).matches?(SITEMAP_ROOT)
    end

    # `<` followed, case-insensitively, by one of SITEMAP_TAGS — the literal part of
    # SITEMAP_ROOT, on the raw bytes. Every name is ASCII, so a byte-wise ASCII fold answers
    # the same question the `i` flag does for them.
    private def self.sitemap_prefix?(body : Bytes) : Bool
      i = 0
      n = body.size
      while i < n
        if body.unsafe_fetch(i) == 0x3c_u8 # '<'
          SITEMAP_TAGS.each do |tag|
            return true if tag_at?(body, i + 1, tag)
          end
        end
        i += 1
      end
      false
    end

    # Does `tag` (already lowercase ASCII) sit at `body[at...]`, ignoring ASCII case?
    private def self.tag_at?(body : Bytes, at : Int32, tag : Bytes) : Bool
      return false if at + tag.size > body.size
      k = 0
      while k < tag.size
        b = body.unsafe_fetch(at + k)
        b |= 0x20_u8 if b >= 0x41_u8 && b <= 0x5a_u8 # fold A-Z
        return false unless b == tag.unsafe_fetch(k)
        k += 1
      end
      true
    end

    private def self.scan_text(body : Bytes) : String
      slice = body.size > MAX_SCAN ? body[0, MAX_SCAN] : body
      text(slice)
    end

    # A response body as a String the PCRE2 scans above can be run over. This measured 130µs
    # on a valid 40 KB page against 9µs for the cheap check, and the fuzz matcher and the
    # intercept filter were paying the same toll with the slow spelling — so the reasoning and
    # the code moved to `Gori::Utf8`, which is where the numbers now live.
    private def self.text(slice : Bytes) : String
      Gori::Utf8.text(slice)
    end
  end
end
