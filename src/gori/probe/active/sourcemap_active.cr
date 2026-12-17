require "./types"
require "../passive/sourcemap"
require "../../discover/url"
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
      # Budget, through `dedup_key`. A followed reference is keyed on the origin and the map path
      # without its query, so each map is fetched once however many cache-busting `?v=` values
      # point at it. A guess is keyed on the script's DIRECTORY, so a build that ships no maps
      # costs one request per directory, not one per chunk. Accepted miss: when the first script
      # probed in a directory has no map and a sibling has one, the sibling is never guessed.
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
        class_getter sources_content : Regex { /"sourcesContent"\s*:/ }

        record Target, path : String, key : String

        def info : RuleInfo
          RuleInfo.new("sourcemap_active", "Source map served (active)",
            "Fetches the source map a captured script references (or <script>.map when it names none) " \
            "and confirms a version-3 map is served.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          target(detail).try(&.key)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          t = target(detail) || return nil
          request = rebuild(detail.request_head, nil) do |lines|
            drop_headers!(lines, DROP)
            rl = lines[0].split(' ')
            lines[0] = "GET #{t.path} #{rl[2]}" if rl.size == 3
          end
          Plan.new(request, [Param.new("path", t.path, "")], t.key)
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
          t.starts_with?('{') && version_3.matches?(t) && map_key.matches?(t)
        end

        # The header form, then the comment in the body's tail. Not the passive rule's prefix
        # scan: this runs on every JavaScript flow, and the shared prefix costs a 256 KiB copy and
        # scan per flow where the tail is a slice. Known miss: a comment outside the last
        # `TAIL_WINDOW` bytes, which then reads as no reference and is guessed instead.
        private def reference(detail : Store::FlowDetail) : String?
          head = detail.response_head || return nil
          resp = Proxy::Codec::Http1.parse_response_head(head)
          resp.headers.get?("SourceMap") || resp.headers.get?("X-SourceMap") ||
            Passive::SourceMap.tail_reference(head, detail.response_body)
        end

        # The map to ask for and the key that bounds how often, or nil when this flow seeds none.
        # `dedup_key` and `plan` both come through here, so the two cannot drift.
        private def target(detail : Store::FlowDetail) : Target?
          return nil unless script?(detail)
          base = Discover::Url.parse(detail.row.url) || return nil
          origin = "#{info.id}|#{base.scheme}://#{base.host}:#{base.port}"
          if ref = reference(detail)
            followed(base, origin, ref)
          else
            guessed(base, origin)
          end
        end

        # A well-formed GET answered 2xx with JavaScript.
        private def script?(detail : Store::FlowDetail) : Bool
          row = detail.row
          return false unless row.method == "GET" && (status = row.status) && 200 <= status < 300
          ct = row.content_type.try(&.downcase) || return false
          (ct.includes?("javascript") || ct.includes?("ecmascript")) && origin_seed?(detail)
        end

        private def followed(base : Discover::Url::Parts, origin : String, ref : String) : Target?
          abs = Discover::Url.resolve(base, ref) || return nil
          map = Discover::Url.parse(abs) || return nil
          return nil unless map.scheme == base.scheme && map.host == base.host && map.port == base.port
          return nil unless Proxy::Codec::Http1.request_token_safe?(map.path)
          Target.new(map.path, "#{origin}|#{map.path}")
        end

        private def guessed(base : Discover::Url::Parts, origin : String) : Target?
          path = base.path
          slash = path.rindex('/') || return nil
          return nil if slash == path.size - 1 || !Proxy::Codec::Http1.request_token_safe?(path)
          Target.new("#{path}.map", "#{origin}|dir:#{path[0..slash]}")
        end
      end
    end
  end
end
