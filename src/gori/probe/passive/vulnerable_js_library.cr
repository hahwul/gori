require "uri"
require "./rule"
require "./sri"

module Gori
  module Probe
    module Passive
      # A page loading a JavaScript library version with a published advisory (category
      # "client"). Fires only below a fixed-in version in `libraries`; which libraries a site
      # runs at all is `tech`'s fingerprint, not this rule's. Only advisories a browser-loaded
      # copy is exposed to are listed: a ReDoS that stalls the user's own tab (moment) or a
      # template compiler fed by the site itself (Handlebars) is not a finding about the page.
      #
      # Where a version is read, and nowhere else:
      #   * the URL of a `<script src>` (or WP Rocket's deferred `data-rocket-src`) in an HTML
      #     page, outside an HTML comment, or the URL of a JavaScript response itself. The file
      #     name must be the library's own build (`jquery.min.js`, `jquery-3.4.1.slim.js`,
      #     `bootstrap.bundle.js`, with a content hash such as `.55e7cbb9ba48` allowed before
      #     `.js`), and the version must sit right after one of the library's names:
      #     `jquery-1.12.4.min.js`, `jquery.1.12.4.min.js`, `/ajax/libs/jquery/1.12.4/`,
      #     `jquery@1.12.4`, or the `?ver=1.12.4` WordPress core gives its own bundled scripts
      #     under `/wp-includes/`;
      #   * the leading banner comment of a JavaScript response, in its first KiB: a line that
      #     opens with the library's banner and ends the way that library's banner does
      #     (`/*! jQuery v1.12.4 |`, `/*! jQuery v1.8.3 jquery.com |`, a slim build's excluded
      #     module list, ` * Bootstrap v3.3.7 (`);
      #   * the assignment that holds the version in the library's own code, wherever it is in a
      #     JavaScript response (`from_bundle`). A bundler drops the banner and keeps this one.
      # `pkg@4.3` on a package CDN is a range, so it counts as the newest version in it.
      # A version is digits and dots that end the token: `3.5.0-rc1` and `3.4.1+build` are
      # refused, since a suffix can mean a fix the number does not show.
      #
      # Refused look-alikes: the text of a changelog or docs page (only script URLs are read from HTML),
      # a sibling package (`jquery.ui`, `jquery-migrate`, `jquery.validate`, `jquery.mobile-1.4.5`,
      # `lodash.merge`, `angular-route`, Angular 2+'s `@angular/core`), a library name inside a longer
      # one (`myjquery-1.2.3.js`, `jquery.1.2.3.plugin.js`), a number in the path that is not next to
      # the name (`/static/1.2.3/jquery.min.js`), a `?v=` cache-buster, a `?ver=` anywhere but
      # `/wp-includes/` (a plugin's defaults to WordPress's own version, and elsewhere it is an app's
      # release), a banner naming a different product (`Datepicker for Bootstrap v1.9.0`) or a
      # requirement (`jQuery v1.7.0 (or newer)`), builds without the vulnerable code (`lodash.core.js`),
      # and the Bootstrap stylesheet.
      #
      # A JavaScript response is read only when the browser fetched it for the same site
      # (`Sec-Fetch-Site`, else a same-host `Referer`), so a CDN's own flow is not reported.
      #
      # Known FNs: WordPress's `1.12.4-wp` (a vendor backport nobody here can say the contents
      # of), a self-hosted script fetched with no `Sec-Fetch-Site` and no `Referer`, a library
      # other than jQuery, DOMPurify and PDF.js inside a bundle under another name, a minified
      # build with no banner version and no version in its URL (lodash prints none), a Swagger UI
      # served under a URL without its version, and a CDN that percent-encodes the version.
      class VulnerableJsLibrary < Rule
        def info : RuleInfo
          RuleInfo.new("vulnerable_js_library", "Outdated JavaScript library",
            "Flags a page that loads a jQuery, jQuery UI, AngularJS, Bootstrap, lodash, PDF.js, DOMPurify or Swagger UI version with a published advisory, read from its script URL, its banner or its code in a bundle.",
            Category::CLIENT)
        end

        alias Version = {Int32, Int32, Int32}

        # `from` is inclusive and `fixed` exclusive; `note` names the advisory and its fix.
        record Advisory, from : Version, fixed : Version, note : String

        record Library, name : String, aliases : Array(String), file : Regex, banner : Regex?,
          advisories : Array(Advisory) do
          def advisory(v : Version) : Advisory?
            advisories.find { |a| v >= a.from && v < a.fixed }
          end
        end

        # A fourth numeric part refuses (`1.12.4.1`); a content hash after the version does not.
        VER = "(\\d{1,4}\\.\\d{1,4}(?:\\.\\d{1,4})?)(?![\\w+-]|\\.\\d{1,4}(?![0-9a-f]))"
        # `bootstrap-3.3.7-dist/`, the folder the release archive unpacks to.
        DIST        = "(\\d{1,4}\\.\\d{1,4}(?:\\.\\d{1,4})?)-dist(?=/)"
        BANNER_LEAD = "(?m)^[\\s*!/]*(?:@license\\s+)?"
        # What follows the version in each library's real banner, so a requirement such as
        # `jQuery v1.7.0 (or newer)` in a plugin's header is not read as the library itself.
        LINE_END   = "[ \\t]*\\r?$"
        JQUERY_END = "(?:[ \\t]+(?:jquery\\.com[ \\t]+)?\\||[ \\t]+-[\\w/,-]+[ \\t]*\\||#{LINE_END})"
        PAREN_END  = "[ \\t]+[(<]"
        PIPE_END   = "[ \\t]+\\|"
        ANY        = {0, 0, 0}

        private def self.file(base : String, suffix : String? = nil) : Regex
          extra = suffix ? "(?:[.-]#{suffix})?" : ""
          /\A#{base}(?:[-.]v?\d[\d.]*)?#{extra}(?:\.min)?(?:[.-][0-9a-f]{8,64})?\.m?js\z/
        end

        private def self.banner(lead : String, tail : String) : Regex
          Utf8.tolerant(Regex.new("#{BANNER_LEAD}#{lead}#{VER}#{tail}"))
        end

        class_getter libraries : Array(Library) do
          [
            Library.new("jQuery", ["jquery"], file("jquery", "slim"),
              banner("jQuery(?: JavaScript Library)? v", JQUERY_END),
              [Advisory.new(ANY, {3, 5, 0}, "XSS in htmlPrefilter (CVE-2020-11022) fixed in 3.5.0")]),
            # `/ui/1.12.1/jquery-ui.min.js` is where code.jquery.com keeps it.
            Library.new("jQuery UI", ["jqueryui", "jquery-ui", "jquery.ui", "ui"], file("jquery-ui", "custom"),
              banner("jQuery UI (?:- )?v?", "(?: - \\d{4}-|#{LINE_END})"),
              [Advisory.new(ANY, {1, 13, 2}, "XSS in widget options and labels (CVE-2021-41184/CVE-2022-31160) fixed by 1.13.2")]),
            Library.new("AngularJS", ["angular.js", "angularjs", "angular"], file("angular"),
              banner("AngularJS v", LINE_END),
              [Advisory.new(ANY, {2, 0, 0}, "end of life since 2022 with known sandbox escapes and XSS")]),
            Library.new("Bootstrap", ["bootstrap", "twitter-bootstrap"], file("bootstrap", "bundle"),
              banner("Bootstrap v", PAREN_END),
              [Advisory.new(ANY, {3, 4, 1}, "XSS in tooltip data-template (CVE-2019-8331) fixed in 3.4.1"),
               Advisory.new({4, 0, 0}, {4, 3, 1}, "XSS in tooltip data-template (CVE-2019-8331) fixed in 4.3.1")]),
            Library.new("lodash", ["lodash.js", "lodash"], file("lodash"),
              banner("lodash v?", PAREN_END),
              [Advisory.new(ANY, {4, 17, 21}, "prototype pollution (CVE-2020-8203) and template command injection (CVE-2021-23337) fixed by 4.17.21")]),
            Library.new("PDF.js", ["pdf.js", "pdfjs-dist"], file("pdf"),
              banner("pdfjsVersion = ", LINE_END),
              [Advisory.new(ANY, {4, 2, 67}, "script execution from a crafted PDF (CVE-2024-4367) fixed in 4.2.67")]),
            Library.new("DOMPurify", ["dompurify", "purify"], file("purify"),
              banner("DOMPurify ", PIPE_END),
              [Advisory.new(ANY, {2, 5, 4}, "mutation XSS sanitizer bypass (CVE-2024-45801/CVE-2024-47875) fixed in 2.5.4"),
               Advisory.new({3, 0, 0}, {3, 1, 3}, "mutation XSS sanitizer bypass (CVE-2024-45801/CVE-2024-47875) fixed in 3.1.3")]),
            # 3.x prints no banner; the one of 2.x is not one this list has an advisory for.
            Library.new("Swagger UI", ["swagger-ui-dist", "swagger-ui"], file("swagger-ui", "bundle"), nil,
              [Advisory.new({3, 14, 1}, {3, 38, 0}, "DOM XSS through the page's url and configUrl parameters fixed in 3.38.0")]),
          ]
        end

        # The version right after one of the library's names, at the start of a path segment.
        class_getter path_versions : Array(Regex) do
          libraries.map do |library|
            names = library.aliases.map { |a| Regex.escape(a) }.join('|')
            Utf8.tolerant(Regex.new("(?:\\A|/)(?:#{names})(?:@|/|-v?|\\.)(?|#{VER}|#{DIST})"))
          end
        end

        # `code.angularjs.org/1.6.9/angular.min.js`: that host serves nothing else.
        class_getter angular_host : Regex { Utf8.tolerant(Regex.new("\\A\\s*(?:https?:)?//code\\.angularjs\\.org/#{VER}/", Regex::Options::IGNORE_CASE)) }
        class_getter query_version : Regex { Utf8.tolerant(Regex.new("(?:\\A|&)ver=#{VER}(?:&|\\z)")) }
        class_getter script_src : Regex { Utf8.tolerant(/\s(?:data-rocket-)?src\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i) }

        BANNER_WINDOW = 1024
        # Vulnerable builds named per page.
        MAX_LIBRARIES = 32

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          if ctx.js?
            return unless own_site_script?(ctx)
            from_url(ctx, acc, ctx.req.target)
            from_banner(ctx, acc)
            from_bundle(ctx, acc)
          elsif ctx.html?
            from_page(ctx, acc)
          end
        end

        # A script the site serves to its own pages. Passive analysis also reads out-of-scope
        # flows, and a CDN that hosts every old jQuery is not the site at fault: the page that
        # loads one names it in its `<script src>`, and that page's flow reports it. The browser's
        # `Sec-Fetch-Site` decides; without it, a `Referer` on the script's own host does.
        private def own_site_script?(ctx : Context) : Bool
          headers = ctx.req.headers
          if site = headers.get?("Sec-Fetch-Site")
            site = site.strip.downcase
            return site == "same-origin" || site == "same-site"
          end
          return false unless referer = headers.get?("Referer")
          host = URI.parse(referer.scrub.strip).host || return false
          host.downcase.rchop('.') == ctx.host.downcase.rchop('.')
        rescue URI::Error
          false
        end

        private def from_page(ctx : Context, acc : Array(Detection)) : Nil
          comments = nil.as(Array({Int32, Int32})?)
          seen = Set({String, String}).new
          ctx.subresource_tags.each do |(at, tag)|
            next unless tag.size > 7 && tag[1, 6].compare("script", case_insensitive: true) == 0
            next unless m = VulnerableJsLibrary.script_src.match(tag)
            next unless hit = url_hit(m[1]? || m[2]? || m[3])
            spans = comments ||= comment_spans(ctx.client_body_text || "")
            next if inside?(spans, at)
            next unless seen.add?({hit[0].name, hit[1]})
            report(ctx, acc, *hit)
            break if seen.size == MAX_LIBRARIES
          end
        end

        # `spans` are ordered and disjoint: the last one that starts at or before `at` decides.
        private def inside?(spans : Array({Int32, Int32}), at : Int32) : Bool
          after = spans.bsearch_index { |(s, _)| s > at } || spans.size
          after > 0 && at < spans[after - 1][1]
        end

        # Read only once a script names a vulnerable version, which almost no page does.
        private def comment_spans(text : String) : Array({Int32, Int32})
          spans = [] of {Int32, Int32}
          text.scan(Sri.comment) { |c| spans << {c.byte_begin(0), c.byte_end(0)} }
          spans
        end

        private def from_url(ctx : Context, acc : Array(Detection), url : String) : Nil
          if hit = url_hit(url)
            report(ctx, acc, *hit)
          end
        end

        private def from_banner(ctx : Context, acc : Array(Detection)) : Nil
          return unless (text = ctx.client_body_text) && leading_comment?(text.to_slice)
          head = text.byte_slice(0, {text.bytesize, BANNER_WINDOW}.min)
          VulnerableJsLibrary.libraries.each do |library|
            next unless (m = library.banner.try(&.match(head))) && (advisory = advisory_for(library, m[1]))
            report(ctx, acc, library, m[1], advisory)
          end
        end

        # What a library says of its own version in its code, which a bundler keeps when it drops the
        # banner and the file name. Read with what stands beside it in that library's source: a lone
        # `version:"1.2.3"` is anybody's. A minified jQuery keeps it in a `variable`.
        class_getter embedded : Array({String, Regex}) do
          [
            {"jQuery", /\bjquery\s*+:\s*+["`]#{VER}[^"`]{0,400}["`]\s*+,\s*+(?:\/\/[^\n]{0,120}\n\s*+)?(?:constructor|length)\s*+:/},
            {"jQuery", /\.fn\s*+=\s*+[\w$]{1,20}\.prototype\s*+=\s*+\{\s*+(?:\/\/[^\n]{0,120}\n\s*+)?jquery\s*+:\s*+(?<variable>[\w$]{1,20}+)\s*+,\s*+constructor\s*+:/},
            {"DOMPurify", /\.version\s*=\s*["'`]#{VER}["'`]\s*[,;]\s*[\w$]+\.removed\s*=/},
            {"lodash", /\.VERSION\s*=\s*["'`]#{VER}["'`]\s*,\s*[\w$]+\((?:\[\s*["'`]bind["'`]\s*,\s*["'`]bindKey["'`]|["'`]bind bindKey )/},
            {"lodash", /\bVERSION\s*+=\s*+["'`]#{VER}["'`]\s*+;\s*+(?:\/\*++[^*]{0,120}\*\/\s*+)?var\s++LARGE_ARRAY_SIZE\b/},
            # `$.ui=$.ui||{};var version=$.ui.version="1.12.1"`, and before 1.11 `$.extend($.ui,{version:"1.10.3",keyCode:{`.
            {"jQuery UI", /\.ui\s*=\s*[\w$]+\.ui\s*\|\|\s*\{\s*\}\s*[;,)]+\s*(?:var\s+[\w$]+\s*=\s*)?[\w$]+\.ui\.version\s*=\s*["'`]#{VER}["'`]/},
            {"jQuery UI", /\.extend\(\s*[\w$]+\.ui\s*,\s*\{\s*version\s*:\s*["'`]#{VER}["'`]\s*,\s*keyCode\s*:/},
            {"AngularJS", /\bfull\s*:\s*["'`]#{VER}["'`]\s*,\s*major\s*:\s*\d+\s*,\s*minor\s*:\s*\d+\s*,\s*dot\s*:\s*\d+\s*,\s*codeName\s*:/},
            {"Bootstrap", /\.VERSION\s*=\s*["'`](?=3\.)#{VER}["'`]\s*[,;]\s*[\w$]+\.TRANSITION_DURATION\s*=\s*150\b/},
            {"PDF.js", /\bdocId(?:\s*:\s*[\w$.]{1,30}+)?\s*,\s*apiVersion\s*:\s*["'`](?=\d+\.\d+\.)#{VER}["'`]/},
          ].map { |(name, re)| {name, Utf8.tolerant(re)} }
        end
        class_getter ui_widget : Regex { Utf8.tolerant(/\.widget\s*\(\s*["'`]ui\.|\.[wW]idget\s*=\s*function\b|\.ui\.(?:mouse|keyCode)\b/) }
        WIDGET_WINDOW   = 20_000
        class_getter version_variable : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]{1,20})\s*=\s*["`]#{VER}[^"`]{0,400}["`]/) }
        VARIABLE_WINDOW = 8_000

        private def from_bundle(ctx : Context, acc : Array(Detection)) : Nil
          return unless text = ctx.long_script_text || ctx.client_body_text
          VulnerableJsLibrary.embedded.each do |(name, re)|
            next unless ctx.sieve.may?(re) && (m = re.match(text))
            next if name == "jQuery UI" && !m[0].includes?("keyCode") && !widgets_behind?(text, m.byte_end(0)) # another kit's `ui`
            version = (variable = m["variable"]?) ? variable_version(text, m.byte_begin(0), variable) : m[1]
            next unless version
            library = VulnerableJsLibrary.libraries.find!(&.name.== name)
            if advisory = advisory_for(library, version)
              report(ctx, acc, library, version, advisory)
            end
          end
        end

        private def widgets_behind?(text : String, at : Int32) : Bool
          VulnerableJsLibrary.ui_widget.matches?(Utf8.text(text.to_slice[at, {WIDGET_WINDOW, text.bytesize - at}.min]))
        end

        # `var f="3.4.1",…;k.fn=k.prototype={jquery:f,`
        private def variable_version(text : String, at : Int32, name : String) : String?
          bytes = text.to_slice
          from = {at - VARIABLE_WINDOW, 0}.max
          # Not in front of a function that has a parameter of that name.
          from = JsScan.declared_at(bytes, from, at, name)
          found = nil
          Utf8.text(bytes[from, at - from]).scan(VulnerableJsLibrary.version_variable) { |m| found = m[2] if m[1] == name }
          found
        end

        # The body opens, after a BOM and whitespace, with a `/*` or `//` comment. Read from the
        # bytes so the common bundle, which opens with code, copies nothing.
        private def leading_comment?(bytes : Bytes) : Bool
          i = bytes.size >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF ? 3 : 0
          limit = {bytes.size, BANNER_WINDOW}.min
          while i < limit && bytes[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          i + 1 < limit && bytes[i] == '/'.ord && (bytes[i + 1] == '*'.ord || bytes[i + 1] == '/'.ord)
        end

        # The library, version and advisory of a script URL naming a vulnerable build.
        private def url_hit(url : String) : {Library, String, Advisory}?
          path, query = split_url(url)
          slash = path.rindex('/')
          name = slash ? path[(slash + 1)..] : path
          VulnerableJsLibrary.libraries.each_with_index do |library, i|
            next unless library.file.matches?(name) || package?(library, name) || (library.name == "jQuery UI" && VulnerableJsLibrary.wordpress_ui.matches?(path))
            m = VulnerableJsLibrary.path_versions[i].match(path) || version_elsewhere(library, url, path, query)
            # `/ui/1.0.3/` anywhere else is that site's own version.
            return if m && m[0].starts_with?("/ui/") && !url.downcase.includes?("//code.jquery.com/")
            return unless m && (advisory = advisory_for(library, m[1], newest: m[0].includes?('@')))
            return {library, m[1], advisory}
          end
          nil
        end

        # WordPress serves jQuery UI as one file per widget, each with the library's version in `?ver=`.
        class_getter wordpress_ui : Regex { /\/wp-includes\/js\/jquery\/ui\/[\w\-]{1,40}(?:\.min)?\.js\z/ }

        # The version where only the host or WordPress says that it is the library's.
        private def version_elsewhere(library : Library, url : String, path : String, query : String?) : Regex::MatchData?
          if library.name == "AngularJS" && (m = VulnerableJsLibrary.angular_host.match(url.scrub))
            return m
          end
          VulnerableJsLibrary.query_version.match(query) if query && path.includes?("/wp-includes/")
        end

        # `https://cdn.jsdelivr.net/npm/jquery@3.4.1`: a package CDN serves the library's own build
        # for the package name and version alone.
        private def package?(library : Library, name : String) : Bool
          package, at, _ = name.partition('@')
          !at.empty? && package != "ui" && library.aliases.includes?(package)
        end

        # The lowercased path and query of an absolute, scheme-relative or relative URL.
        private def split_url(url : String) : {String, String?}
          u = url.scrub.strip.downcase
          if hash = u.index('#')
            u = u[0, hash]
          end
          if (sep = u.index("//")) && (sep == 0 || u[0, sep].ends_with?(':'))
            u = (slash = u.index('/', sep + 2)) ? u[slash..] : "/"
          end
          path, q, query = u.partition('?')
          {path, q.empty? ? nil : query}
        end

        # `bootstrap@4.3` on a package CDN is a range, which serves the newest 4.3.x (`newest`).
        private def advisory_for(library : Library, version : String, newest : Bool = false) : Advisory?
          parts = version.split('.').map(&.to_i)
          library.advisory({parts[0], parts[1], parts[2]? || (newest ? Int32::MAX : 0)})
        end

        private def report(ctx : Context, acc : Array(Detection), library : Library, version : String,
                           advisory : Advisory) : Nil
          evidence = "#{library.name} #{version}: #{advisory.note}"
          return if acc.any? { |d| d.code == "vulnerable_js_library" && d.evidence == evidence }
          acc << Detection.new("vulnerable_js_library", Category::CLIENT, ctx.host, ctx.url,
            "Outdated JavaScript library", Store::Severity::Low, evidence, ctx.fid)
        end
      end
    end
  end
end
