require "./types"
require "../passive/sourcemap"
require "../../discover/url"
require "../../media_type"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The confirming twin of passive `sourcemap`, which cannot tell whether the `.map` a script
      # names is actually deployed. One GET for the map, on a 2xx JavaScript response to a GET.
      #
      # Target. The script's own reference (the `SourceMap` header or the `sourceMappingURL`
      # comment at the end of the body, `Passive::SourceMap.tail_reference`) resolved against the script URL as a
      # browser would (`Discover::Url.resolve`). A `data:` map is refused (passive reports it, and
      # there is nothing to fetch), and so is any reference that resolves to another scheme, host
      # or port. With no reference the guess is `<script path>.map`, query dropped. The reference
      # is page-authored text: `Discover::Url.parse` percent-encodes what merely breaks a request
      # line and leaves CR and LF raw, and `Codec::Http1.request_token_safe?` then refuses them.
      #
      # Budget, through `dedup_key`: one request per origin and script DIRECTORY, whether the map
      # is followed or guessed, so a build of many chunks costs one fetch and the key reads the
      # row alone, never the body (a reference can sit at the end of a 1 MiB gzip bundle, and
      # inflating it for every JavaScript flow cost 237 µs and 1.1 MB). `plan` runs once per
      # directory and still follows the reference of the script it is handed. Accepted miss: when
      # the first script probed in a directory has no served map and a sibling does, the sibling
      # is never fetched. A script whose reference is unusable (`data:`, another origin) plans
      # nothing, which leaves the key unclaimed for the next script in that directory.
      #
      # Request: the captured one (headers and cookies kept, since a map behind the same session
      # is still served to that session) with only the target changed, minus the conditional and
      # range headers, which would turn the map into a 304 or a 206 slice.
      #
      # Confirmation, on the response PREFIX: a map is usually larger than the 64 KiB body cap,
      # so a full JSON parse is not available. A 200 whose body, after an optional `)]}'` XSSI
      # guard and whitespace, opens a JSON object, and whose prefix holds `"version": 3` and one
      # of `"sources"`, `"mappings"` or `"sections"` as keys. Inside a JSON string the quotes are
      # escaped (`\"sources\":`), and the closing `\"` keeps those from matching. An
      # SPA fallback page, a JSON error object, a version-2 map and an empty body all fail it.
      class SourcemapActive < Rule
        XSSI = ")]}'"

        # The request headers a fetch of a different resource must not carry.
        DROP = Set{"if-none-match", "if-modified-since", "if-match", "if-unmodified-since",
                   "if-range", "range", "content-length", "transfer-encoding"}

        class_getter version_3 : Regex { /"version"\s*:\s*3(?![0-9.eE])/ }
        class_getter map_key : Regex { /"(?:sources|mappings|sections)"\s*:/ }
        # Parcel writes `mappings` first and `version` last, past any prefix. Segments of base64 VLQ.
        class_getter mappings_first : Regex { /\A\{\s*"mappings"\s*:\s*"[A-Za-z0-9+\/;,]*[;,][A-Za-z0-9+\/;,]{8}/ }
        class_getter sources_content : Regex { /"sourcesContent"\s*:/ }

        def info : RuleInfo
          RuleInfo.new("sourcemap_active", "Source map served (active)",
            "Fetches the source map a captured script references (or <script>.map when it names none) " \
            "and confirms a version-3 map is served.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          key(detail).try(&.[1])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          base, key = key(detail) || return nil
          ref = reference(detail)
          path = ref ? followed(base, ref) : guessed(base)
          return nil unless path
          request = rebuild(detail.request_head, nil) do |lines|
            drop_headers!(lines, DROP)
            rl = lines[0].split(' ')
            lines[0] = "GET #{path} #{rl[2]}" if rl.size == 3
          end
          Plan.new(request, [Param.new("path", path, "")], key)
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless result.ok? && probe_status(result) == 200
          text = decoded_text(result)
          return [] of Detection unless SourcemapActive.map?(text)
          path = plan.params.first.name
          evidence = Passive::SourceMap.safe_ref(path).gsub(',', "")
          evidence += " (sourcesContent)" if SourcemapActive.sources_content.matches?(text)
          [Detection.new("sourcemap_active", Category::INFOLEAK, detail.row.host,
            origin_url(detail.row.url) + path, "Source map served for a production script",
            Store::Severity::Low, evidence, detail.row.id)]
        rescue
          [] of Detection
        end

        # A version-3 source map, judged on a body prefix.
        def self.map?(text : String) : Bool
          t = text.lchop('\uFEFF').lstrip
          t = t.lchop(XSSI).lstrip if t.starts_with?(XSSI)
          t.starts_with?('{') && ((version_3.matches?(t) && map_key.matches?(t)) || mappings_first.matches?(t))
        end

        # The header form, then the comment in the body's tail. Not the passive rule's prefix
        # scan: the shared prefix costs a 256 KiB copy and scan where the tail is a slice. Known miss: a comment outside the last
        # `TAIL_WINDOW` bytes, which then reads as no reference and is guessed instead.
        private def reference(detail : Store::FlowDetail) : String?
          head = detail.response_head || return nil
          resp = Proxy::Codec::Http1.parse_response_head(head)
          resp.headers.get?("SourceMap") || resp.headers.get?("X-SourceMap") ||
            Passive::SourceMap.tail_reference(head, detail.response_body)
        end

        # The parsed script URL and its key, origin plus directory, from the row and the request
        # head alone. nil when this flow seeds no fetch: not a script, or a directory path.
        private def key(detail : Store::FlowDetail) : {Discover::Url::Parts, String}?
          return nil unless script?(detail)
          base = Discover::Url.parse(detail.row.url) || return nil
          path = base.path
          slash = path.rindex('/') || return nil
          return nil if slash == path.size - 1 || PUBLIC_LIBRARY.matches?(path[slash + 1..])
          {base, "#{info.id}|#{base.scheme}://#{base.host}:#{base.port}|#{path[0..slash]}"}
        end

        # A library that everyone can read already. One script speaks for its directory, so such a
        # file leaves the turn to the application's own.
        PUBLIC_LIBRARY = /\A(?:jquery|bootstrap|popper|swiper|slick|select2|moment|d3|leaflet|lodash|underscore|angular|vue|react(?:-dom)?|axios)(?:[.\-](?:v?\d[\w.]*|core|min|slim|bundle|umd|esm|module|global|prod|production|runtime|ui|migrate|with-locales))*\.js\z/i

        # A well-formed GET answered 2xx with JavaScript.
        private def script?(detail : Store::FlowDetail) : Bool
          row = detail.row
          return false unless row.method == "GET" && (status = row.status) && 200 <= status < 300
          Gori::MediaType.javascript?(row.content_type) && origin_seed?(detail)
        end

        private def followed(base : Discover::Url::Parts, ref : String) : String?
          abs = Discover::Url.resolve(base, ref) || return nil
          map = Discover::Url.parse(abs) || return nil
          return nil unless map.scheme == base.scheme && map.host == base.host && map.port == base.port
          Proxy::Codec::Http1.request_token_safe?(map.path) ? map.path : nil
        end

        private def guessed(base : Discover::Url::Parts) : String?
          Proxy::Codec::Http1.request_token_safe?(base.path) ? "#{base.path}.map" : nil
        end
      end
    end
  end
end
