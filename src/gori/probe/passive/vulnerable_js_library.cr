require "uri"
require "./rule"
require "./sri"

module Gori
  module Probe
    module Passive
      # A page loading a JavaScript library version with a published advisory (category
      # "client"). Fires only below a fixed-in version in `LIBRARIES`; which libraries a site
      # runs at all is `tech`'s fingerprint, not this rule's.
      #
      # Where a version is read, and nowhere else:
      #   * the URL of a `<script src>` in an HTML page (outside an HTML comment), or the URL of
      #     a JavaScript response itself. The file name must be the library's own build
      #     (`jquery.min.js`, `jquery-3.4.1.slim.js`, `bootstrap.bundle.js`), and the version must
      #     sit right after one of the library's names: `jquery-1.12.4.min.js`,
      #     `/ajax/libs/jquery/1.12.4/`, `jquery@1.12.4`, `handlebars-v4.0.5.js`, or the
      #     `?ver=1.12.4` WordPress core gives its own bundled scripts under `/wp-includes/`;
      #   * the leading banner comment of a JavaScript response, in its first KiB: a line that
      #     opens with the library's banner (`/*! jQuery v1.12.4 |`, ` * Bootstrap v3.3.7 (`).
      # A version is digits and dots that end the token: `3.5.0-rc1`, a vendor backport such as
      # WordPress's `1.12.4-wp`, and `3.4.1+build` are refused, since a suffix can mean a fix
      # the number does not show.
      #
      # Refused look-alikes: the text of a changelog or docs page (only script URLs are read
      # from HTML), a sibling package (`jquery-ui`, `jquery-migrate`, `moment-timezone`,
      # `lodash.merge`, `angular-route`, Angular 2+'s `@angular/core`), a library name inside a
      # longer one (`myjquery-1.2.3.js`), a number in the path that is not next to the name
      # (`/static/1.2.3/jquery.min.js`), a `?v=` cache-buster, a `?ver=` anywhere but
      # `/wp-includes/` (a plugin's defaults to WordPress's own version, and elsewhere it is an
      # app's release), a banner naming a
      # different product (`Datepicker for Bootstrap v1.9.0`), builds without the vulnerable
      # code (`handlebars.runtime.js`, `lodash.core.js`), and the Bootstrap stylesheet.
      #
      # A JavaScript response is read only when the browser fetched it for the same site
      # (`Sec-Fetch-Site`, else a same-host `Referer`), so a CDN's own flow is not reported.
      #
      # Known FNs: a self-hosted script fetched with no `Sec-Fetch-Site` and no `Referer`, a
      # library inside a concatenated bundle under another name, a minified build
      # with no banner version and no version in its URL (lodash prints none), and a CDN that
      # percent-encodes the version.
      class VulnerableJsLibrary < Rule
        def info : RuleInfo
          RuleInfo.new("vulnerable_js_library", "Outdated JavaScript library",
            "Flags a page that loads a jQuery, AngularJS, Bootstrap, lodash, Handlebars, moment or DOMPurify version with a published advisory, read from its script URL or banner.",
            Category::CLIENT)
        end

        alias Version = {Int32, Int32, Int32}

        # `from` is inclusive and `fixed` exclusive; `note` names the advisory and its fix.
        record Advisory, from : Version, fixed : Version, note : String

        record Library, name : String, aliases : Array(String), file : Regex, banner : Regex,
          advisories : Array(Advisory) do
          def advisory(v : Version) : Advisory?
            advisories.find { |a| v >= a.from && v < a.fixed }
          end
        end

        VER = "(\\d{1,4}\\.\\d{1,4}(?:\\.\\d{1,4})?)(?![\\w+-]|\\.\\d)"
        # A banner's version ends its line or meets the ` | ` / ` (` that follows it.
        BANNER_END  = "[ \\t]*(?:\\||\\(|\\r?$)"
        BANNER_LEAD = "(?m)^[\\s*!/]*(?:@license\\s+)?"
        ANY         = {0, 0, 0}

        private def self.file(base : String, suffix : String? = nil) : Regex
          extra = suffix ? "(?:[.-]#{suffix})?" : ""
          /\A#{base}(?:-v?\d[\d.]*)?#{extra}(?:\.min)?\.js\z/
        end

        private def self.banner(lead : String) : Regex
          Utf8.tolerant(Regex.new("#{BANNER_LEAD}#{lead}#{VER}#{BANNER_END}"))
        end

        class_getter libraries : Array(Library) do
          [
            Library.new("jQuery", ["jquery"], file("jquery", "slim"),
              banner("jQuery(?: JavaScript Library)? v"),
              [Advisory.new(ANY, {3, 5, 0}, "XSS in htmlPrefilter (CVE-2020-11022) fixed in 3.5.0")]),
            Library.new("AngularJS", ["angular.js", "angularjs", "angular"], file("angular"),
              banner("AngularJS v"),
              [Advisory.new(ANY, {2, 0, 0}, "end of life since 2022 with known sandbox escapes and XSS")]),
            Library.new("Bootstrap", ["bootstrap", "twitter-bootstrap"], file("bootstrap", "bundle"),
              banner("Bootstrap v"),
              [Advisory.new(ANY, {3, 4, 1}, "XSS in tooltip data-template (CVE-2019-8331) fixed in 3.4.1"),
               Advisory.new({4, 0, 0}, {4, 3, 1}, "XSS in tooltip data-template (CVE-2019-8331) fixed in 4.3.1")]),
            Library.new("lodash", ["lodash.js", "lodash"], file("lodash"),
              banner("lodash v?"),
              [Advisory.new(ANY, {4, 17, 21}, "command injection in template (CVE-2021-23337) fixed in 4.17.21")]),
            Library.new("Handlebars", ["handlebars.js", "handlebars"], file("handlebars"),
              banner("handlebars v"),
              [Advisory.new(ANY, {4, 7, 7}, "code execution compiling a template (CVE-2021-23369) fixed in 4.7.7")]),
            Library.new("moment", ["moment.js", "moment"], file("moment", "with-locales"),
              Utf8.tolerant(Regex.new("(?m)\\A\\s*//! moment\\.js[ \\t]*\\r?\\n//! version : " + VER + BANNER_END)),
              [Advisory.new(ANY, {2, 29, 4}, "ReDoS in date parsing (CVE-2017-18214/CVE-2022-31129) fixed in 2.29.4")]),
            Library.new("DOMPurify", ["dompurify", "purify"], file("purify"),
              banner("DOMPurify "),
              [Advisory.new(ANY, {2, 0, 17}, "mutation XSS sanitizer bypass (CVE-2020-26870) fixed in 2.0.17")]),
          ]
        end

        # The version right after one of the library's names, at the start of a path segment.
        class_getter path_versions : Array(Regex) do
          libraries.map do |library|
            names = library.aliases.map { |a| Regex.escape(a) }.join('|')
            Utf8.tolerant(Regex.new("(?:\\A|/)(?:#{names})(?:@|/|-v?)#{VER}"))
          end
        end

        class_getter query_version : Regex { Utf8.tolerant(Regex.new("(?:\\A|&)ver=#{VER}(?:&|\\z)")) }
        class_getter script_src : Regex { Utf8.tolerant(/\ssrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i) }

        BANNER_WINDOW = 1024

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          if ctx.js?
            return unless own_site_script?(ctx)
            from_url(ctx, acc, ctx.req.target)
            from_banner(ctx, acc)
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
          ctx.subresource_tags.each do |(at, tag)|
            next unless tag.size > 7 && tag[1, 6].compare("script", case_insensitive: true) == 0
            next unless m = VulnerableJsLibrary.script_src.match(tag)
            next unless hit = url_hit(m[1]? || m[2]? || m[3])
            spans = comments ||= comment_spans(ctx.client_body_text || "")
            next if spans.any? { |(s, e)| s <= at && at < e }
            report(ctx, acc, *hit)
          end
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
            next unless (m = library.banner.match(head)) && (advisory = advisory_for(library, m[1]))
            report(ctx, acc, library, m[1], advisory)
          end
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
            next unless library.file.matches?(name)
            m = VulnerableJsLibrary.path_versions[i].match(path)
            if m.nil? && query && path.includes?("/wp-includes/")
              m = VulnerableJsLibrary.query_version.match(query)
            end
            return unless m && (advisory = advisory_for(library, m[1]))
            return {library, m[1], advisory}
          end
          nil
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

        private def advisory_for(library : Library, version : String) : Advisory?
          parts = version.split('.').map(&.to_i)
          library.advisory({parts[0], parts[1], parts[2]? || 0})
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
