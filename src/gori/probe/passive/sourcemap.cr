require "./rule"
require "../../utf8"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Passive
      # Source maps shipped alongside a production script (category "infoleak"): a
      # `//# sourceMappingURL=…` comment (or a `SourceMap:` / `X-SourceMap:` response header)
      # hands anyone the recipe for reconstructing the ORIGINAL sources — pre-minification names,
      # developer comments, internal paths, dead code, sometimes whole unshipped modules.
      #
      # The reference itself is the binary signal, so the check is exact: either the comment/
      # header is there or it isn't. What passive analysis CANNOT do is fetch the `.map` to prove
      # it's actually served (many builds emit the comment but never deploy the file), so a plain
      # reference is Info, "verify the .map is reachable". An INLINE map (`data:` URI) needs no
      # such verification — the sources are embedded in the very response we captured — so that
      # one is Low.
      #
      # The map itself, when it is what was captured, is proof and Low as well.
      #
      # JS responses only. A CSS `sourceMappingURL` is the same class of exposure but a much
      # smaller one (a preprocessor's stylesheet), and is left out to keep the rule's signal high.
      class SourceMap < Rule
        def info : RuleInfo
          RuleInfo.new("sourcemap", "Source map exposure",
            "Flags production JavaScript that points at its source map, from which the original sources can be reconstructed, and the map itself when that is what was served.",
            Category::INFOLEAK)
        end

        # `//# sourceMappingURL=…`, the legacy `//@` form, and the block-comment `/*# … */` form.
        # Group 1 is a `data:` URI, which must carry its payload: style-loader and css-loader BUILD
        # such a comment at run time (`…;base64,".concat(btoa(…))`), and that piece of code is no map.
        # Group 2 is a URL, which must reach the end of the comment: in a string or a template
        # (`"//# sourceMappingURL=" + name`, `` `…=${name}` ``) a quote or a `${` stands there.
        # Possessive and bounded: a run with no end to it exhausted PCRE's stack, which raises, and a
        # run of such comments was read again from each of them.
        class_getter marker : Regex do
          Utf8.tolerant(/\/[\/*][#@]\s{0,8}+sourceMappingURL\s{0,8}+=\s{0,8}+(?:(data:[^\s'"*,\\\x60]{0,200}+,(?=[A-Za-z0-9+\/=%_\-]{16})[^\s'"*\\\x60]++)|(?!data:)([^\s'"*\\\x60$<>{}#]{1,1024}+(?:\$(?!\{)[^\s'"*\\\x60$<>{}#]{0,1024}+){0,4}+)(?=\s|\*\/|\z))/)
        end

        # MARKER opens on `//`, a byte pair that occurs constantly in a minified bundle (every
        # URL, every regex literal), so PCRE's first-byte optimization can't skip ahead on it and
        # a prefilter really does pay here. But the prefilter has to be a REGEX, not a
        # `String#includes?`: over the 256 KiB `client_body_text` a JS bundle actually reaches,
        # `includes?` measured 324.8µs — worse than running MARKER unguarded (96.9µs) — because
        # it is a naive byte search, while PCRE2 memchr-skips a pure literal in 69.5µs. Same
        # trap the `includes?` guards in `debug_mode_exposed` fell into; the fix is the same, and
        # the two-stage structure is kept because here the second stage genuinely is the slow one.
        class_getter needle : Regex { Utf8.tolerant(/sourceMappingURL/) }

        # The last reference in `text`: a bundler appends its own, and what comes earlier is a
        # bundled module's or code that handles such comments.
        def self.comment(text : String) : String?
          return unless needle.matches?(text)
          found = nil
          text.scan(marker) { |m| found = m[1]? || m[2]? }
          found
        end

        # The comment sits at the very END of a bundle, i.e. exactly where the shared body prefix
        # (Context::CLIENT_BODY_CAP) gets cut — the big production bundles that matter most would
        # be the ones systematically missed. So when the prefix scan comes up empty AND the shared
        # decode holds more than that prefix (`ctx.long_script`), look at the tail. JS responses
        # only, and only after the prefix scan has already missed.
        TAIL_WINDOW = 8 * 1024

        # A library that everyone can read already: its map tells nothing about the site, and one that
        # is met first would stand in the issue for the application's own. A hash with no version in front
        # is a bundler's, which names a chunk of the application so (`vue.8ab412cd.js`).
        class_getter public_library : Regex { /\A(?:jquery|bootstrap|popper|swiper|slick|select2|moment|d3|leaflet|lodash|underscore|angular|vue|react(?:-dom)?|axios|purify|chart(?=[.\-](?:v?\d|min|umd))|htmx|alpine|sweetalert2?|fullcalendar|gsap|scrolltrigger|socket\.io|dayjs|flatpickr|owl\.carousel|aos|splide|hls|clipboard)(?:[.\-](?:(v?\d{1,3}(?:\.\d+(?=[.\-]))*+(?=[.\-]))|core|min|slim|bundle|umd|esm|module|global|prod|production|runtime|ui|migrate|with-locales|all))*(?(1)(?:[.\-][0-9a-f]{8,64})?(?:[.\-]min)?)\.m?js\z/i }

        def self.public_library?(path : String) : Bool
          SourceMap.public_library.matches?(path.partition('?')[0].rpartition('/')[2].scrub)
        end

        # The hosts that hand out published packages, sources and all.
        PACKAGE_HOSTS = Set{"cdn.jsdelivr.net", "unpkg.com", "cdnjs.cloudflare.com", "esm.sh", "ajax.googleapis.com", "code.jquery.com"}

        def self.package_host?(host : String, path : String) : Bool
          PACKAGE_HOSTS.includes?(host.downcase) || (host.compare("www.gstatic.com", case_insensitive: true) == 0 && path.starts_with?("/firebasejs/"))
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return if SourceMap.public_library?(ctx.req.target) || SourceMap.package_host?(ctx.host, ctx.req.target)
          return check_served(ctx, acc) if SourceMap.map_path.matches?(Utf8.subject(ctx.req.target))
          if (ref = SourceMap.reference(ctx)) && !NO_MAP.includes?(ref.strip) && !empty_map?(ref)
            emit(ctx, acc, ref)
          end
        end

        NO_MAP = Set{"", "/dev/null", "undefined", "null"}

        # The map itself, which leaves nothing to verify: every member may come first behind the version, and
        # a server may put `)]}'` in front of it. Parcel writes the mappings first and the version last. A
        # stylesheet's is left out here too.
        class_getter map_path : Regex { /\A[^?#]{1,1000}(?<!\.css)\.map(?:[?#]|\z)/i }
        class_getter map_open : Regex { Utf8.tolerant(/\A(?:\)\]\}'?[^\n]{0,40}\n)?\s*+\{\s*+(?:"file"\s*+:\s*+"[^"]{0,300}"\s*+,\s*+)?"version"\s*+:\s*+"?3"?\s*+,\s*+"(?:file|sources|sourcesContent|sourceRoot|names|mappings|sections|debugId|engine)"\s*+:|\A\s*+\{\s*+"mappings"\s*+:\s*+"[A-Za-z0-9+\/,;]/) }
        # A list of sources, and one that names more than stylesheets. An indexed map has a list in each of its
        # sections, and may open with an empty one.
        class_getter sources : Regex { Utf8.tolerant(/"sources"\s*+:\s*+\[/) }
        class_getter script_sources : Regex do
          sheet = /[^"?]{1,1000}\.(?:s?css|less|sass|styl)(?:\?[^"]{0,200})?"/
          Utf8.tolerant(/"sources"\s*+:\s*+\[\s*+(?:"#{sheet}\s*+,\s*+){0,100}+"(?!#{sheet})[^"]/)
        end

        private def check_served(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response.try { |resp| (200..299).includes?(resp.status) } && (text = ctx.body_text)
          return unless SourceMap.map_open.matches?(text)
          return if SourceMap.sources.matches?(text) && !SourceMap.script_sources.matches?(text)
          name = Utf8.subject(ctx.req.target).partition('?')[0].rpartition('/')[2]
          return if SourceMap.public_library?(name.sub(/(?:\.m?js)?\.map\z/i, ".js"))
          acc << Detection.new("sourcemap_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            "Source map served with a production script", Store::Severity::Low, SourceMap.safe_ref(name), ctx.fid)
        end

        # An inline map of no source (`{"version":3,"sources":[],"names":[],"mappings":""}`), which a loader
        # appends to a file it did not write.
        private def empty_map?(reference : String) : Bool
          data = reference.lstrip
          return false unless data.bytesize < EMPTY_MAP && data.starts_with?("data:")
          type, comma, payload = data.partition(',')
          return false if comma.empty?
          json = type.includes?(";base64") ? Base64.decode_string(payload) : URI.decode(payload)
          json = json.scrub
          return false if json.matches?(/"sections"\s*:/) # each has a map of its own
          return true if json.matches?(/"mappings"\s*:\s*"[;,]*"/) && !json.matches?(/"sources(?:Content)?"\s*:\s*\[\s*"/)
          # Or of one that has no name and no text (`"sources":[""],"sourcesContent":[" "]`).
          json.matches?(/"sources"\s*:\s*\[\s*(?:""\s*,?\s*)*+\]/) && json.matches?(/"sourcesContent"\s*:\s*\[\s*(?:"(?:\s|\\[nrt])*+"\s*,?\s*)*+\]/)
        rescue Base64::Error
          false
        end

        EMPTY_MAP = 16 * 1024

        # The map this response points at, as written: the header form first, emitted instead of
        # the comment by some bundlers/CDNs and read for any content type, then the comment in a
        # JS body, then the comment in the tail of a body longer than the shared prefix. Shared
        # with `Active::SourcemapActive`, which fetches what this names.
        def self.reference(ctx : Context) : String?
          return nil unless resp = ctx.response
          if hdr = resp.headers.get?("SourceMap") || resp.headers.get?("X-SourceMap")
            return hdr
          end
          return nil unless ctx.js?
          text = ctx.client_body_text
          return nil if text.nil? || text.empty?
          (comment(text) if ctx.sieve.may?(needle)) || tail_text(ctx).try { |tail| comment(tail) }
        end

        private def emit(ctx : Context, acc : Array(Detection), reference : String) : Nil
          inline = reference.lstrip.starts_with?("data:")
          acc << Detection.new("sourcemap_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            "Source map reference in a production script",
            inline ? Store::Severity::Low : Store::Severity::Info,
            inline ? "inline data: URI" : SourceMap.safe_ref(reference), ctx.fid)
        end

        # Last TAIL_WINDOW bytes of the fully decoded body, or nil when the prefix already covered
        # the whole file (nothing left to look at). Decoding is tolerant and never raises.
        private def self.tail_text(ctx : Context) : String?
          ctx.long_script.try { |bytes| tail(bytes) }
        end

        # The comment in the last TAIL_WINDOW bytes of a response body, where bundlers append it.
        # `Active::SourcemapActive` reads only this, never the shared prefix, when it plans a fetch;
        # an unencoded body's tail is a slice of the stored bytes.
        def self.tail_reference(head : Bytes?, body : Bytes?) : String?
          return nil if body.nil? || body.empty?
          decoded, _ = Proxy::Codec::ContentDecode.decode(head, body, Context::SCRIPT_BODY_CAP)
          comment(tail(decoded || body))
        end

        private def self.tail(bytes : Bytes) : String
          # `Utf8.text`, not `String#scrub`: this runs on every capped JS response on the fiber
          # the passive scan shares with the proxy, so ask `valid_encoding?` and repair only what
          # needs it — 70.6µs → 8.4µs over a 16 KiB valid slice. A tail cut at a fixed byte offset
          # CAN land mid-codepoint, and that case walks twice (validate, then scrub) for ~5% over
          # the old spelling; a minified bundle's last 16 KiB is ASCII far more often than not,
          # so the trade is the same one `Gori::Utf8` argues for everywhere else.
          Utf8.text(bytes[{bytes.size - TAIL_WINDOW, 0}.max..])
        end

        # The reference is server-controlled text landing in stored evidence + the TUI: keep it
        # printable and short. A map reference is a URL/filename, so nothing real is lost.
        def self.safe_ref(ref : String) : String
          cleaned = ref.scrub.gsub(/[^\x20-\x7e]/, "")
          cleaned = cleaned[0, 96] if cleaned.size > 96
          cleaned.empty? ? "sourceMappingURL" : cleaned
        end
      end
    end
  end
end
