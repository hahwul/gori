require "./types"
require "./cross_site"
require "./reflected_param"
require "../../ascii_bytes"
require "../../env"
require "../../media_type"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # An API that answers a script with JSON and a browser with a page. Many frameworks go by `Accept`: Django
      # REST framework, Rails and Spring render HTML for one that asks for it, and an old handler sends its JSON
      # as `text/html` to whoever does not ask for JSON. What such an API prints of a parameter is safe in the
      # first answer and a tag in the second, and a link is enough to get that.
      #
      # `reflected_param` sends its canaries with the captured headers and sees the first. This asks once more
      # as a browser does that follows a link: its own headers and the cookies, nothing a script adds. Only an
      # answer that is a page is read, and only a raw `<` or a quote that ends the attribute it stands in is
      # reported. The further requests of `reflected_param` are for a refusal, so they go out only where that
      # was a page.
      #
      # Not where the captured request asked for a page itself, nor where a header signs it in, which no link
      # has.
      class ReflectedNavigation < ReflectedParam
        def info : RuleInfo
          RuleInfo.new("reflected_navigation", "API answer reflected as a page",
            "Asks a JSON endpoint as a browser that follows a link, with a canary in each parameter, and flags an HTML " \
            "answer that prints one unencoded.",
            Category::ACTIVE)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          super.try { |key| own(key) } if api?(detail)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          return nil unless api?(detail)
          asked = super || return nil
          return nil if asked.params.none? { |param| AsciiBytes.contains_ci?(navigation(asked.request), param.canary.to_slice) }
          asked.copy_with(request: navigation(asked.request), dedup_key: own(asked.dedup_key),
            followups: asked.followups.map { |request| navigation(request) })
        end

        # What `ReflectedParam` keys by, under this rule's name.
        private def own(key : String) : String
          "#{info.id}|#{key.partition('|')[2]}"
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          !page?(results[0])
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          super.try { |request| index == plan.followups.size - 1 ? navigation(request) : request }
        end

        protected def graded(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail, closed : Set(String)) : Array(Detection)
          return [] of Detection unless page?(result)
          super.select { |found| found.severity >= Store::Severity::Medium }.map do |found|
            found.copy_with(code: info.id, title: "Reflected parameter in an API answer that a browser gets as a page")
          end
        end

        private def page?(result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result) && Gori::MediaType.html_document?(response_content_type(result))
          shown = Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("Content-Disposition")
          !shown.try(&.lstrip.downcase.starts_with?("attachment"))
        end

        # A GET that a script sent and that was answered with JSON.
        private def api?(detail : Store::FlowDetail) : Bool
          row = detail.row
          return false unless row.method == "GET" && (200..299).includes?(row.status || 0) && Gori::MediaType.json_document?(row.content_type)
          headers = Proxy::Codec::Http1.parse_request_head(detail.request_head).headers
          return false if headers.get?("Accept").try(&.downcase.includes?("text/html"))
          headers.get?("Authorization").nil?
        end

        # A link has no body, and the parameters in it stay behind.
        private def navigation(request : Bytes) : Bytes
          at, size = Env.head_body_separator(request) || {request.size, 0}
          rebuild(request[0, at + size], nil) do |lines|
            kept = lines[1..].select { |line| CrossSite::BROWSER_HEADERS.includes?(header_name(line)) }
            lines[1..] = kept + CrossSite::NAVIGATION
          end
        end
      end
    end
  end
end
