require "./types"
require "./reflected_param"
require "../../ascii_bytes"
require "../../media_type"

module Gori
  module Probe
    module Active
      # The same question as `reflected_param` for a page that was asked for without any parameter. Such a
      # page may still print its own query string: in the canonical link, in the action of a form that
      # posts to itself, in the links of its language menu or its pages. One request adds a parameter
      # that no page knows, with the canary and the marker as its value, and the answer is read as there.
      #
      # Only a raw `<` in the page and a quote that ends the attribute it stands in are reported, under
      # `reflected_param`'s own code: that a page repeats its address escaped is what most of them do.
      #
      # It asks where the page prints its own address or a link that is only a query, once per route.
      class ReflectedQuery < ReflectedParam
        def info : RuleInfo
          RuleInfo.new("reflected_query", "Reflected query string",
            "Adds an unknown parameter to a page that was captured without any and flags it reflected unencoded " \
            "(canonical links, form actions, language and paging links).",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        # The name of the parameter in the evidence; the one sent is made up.
        ANY_NAME = "any name"

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |path| endpoint_key(detail, "GET", route(path)) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path = gate(detail) || return nil
          canary = Miner::Canary.fresh
          request = asking(detail, path, ReflectedParam.probe_value(canary))
          Plan.new(request, [Param.new("query", ANY_NAME, canary, minted: true)], endpoint_key(detail, "GET", route(path)), [request])
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          gate(detail).try { |path| asking(detail, path, "#{ReflectedParam.probe_value(plan.params[0].canary)}#{END_TAG}") }
        end

        private def asking(detail : Store::FlowDetail, path : String, value : String) : Bytes
          rebuild_query(detail.request_head, detail.request_body, path, "#{Miner::Canary.fresh}=#{URI.encode_www_form(value, space_to_plus: false)}")
        end

        protected def graded(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail, closed : Set(String)) : Array(Detection)
          super.select { |found| found.severity >= Store::Severity::Medium }
        end

        # The path of a page that may print its query.
        private def gate(detail : Store::FlowDetail) : String?
          row = detail.row
          return nil unless row.method == "GET" && (200..299).includes?(row.status || 0) && Gori::MediaType.html_document?(row.content_type)
          _, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed || target.includes?('?') || target.includes?('#')
          path = Active.origin_form(target)
          return nil unless path.starts_with?('/') && path.valid_encoding?
          page = detail.response_head.try { |head| decoded_text(head, detail.response_body) } || return nil
          prints_address?(page, path) ? path : nil
        end

        # The last segment behind a `/` or as a whole attribute (`action="cart"`), since a page spells its path
        # in several ways (`\/`, a host in front of it). The home page's is `/`, which every page has.
        private def prints_address?(page : String, path : String) : Bool
          return false if page.empty?
          name = path.rstrip('/').rpartition('/')[2]
          return true if name.empty?
          bytes = page.to_slice
          return true if {"=\"?", "='?", "=?"}.any? { |text| AsciiBytes.index(bytes, text.to_slice) }
          {"/#{name}", "=\"#{name}", "='#{name}", "=#{name}"}.any? { |text| prints?(bytes, text.to_slice) }
        end

        # `/en`, and neither `/english.css` nor, for `/p`, the end of a paragraph.
        private def prints?(bytes : Bytes, text : Bytes) : Bool
          from = 0
          while at = AsciiBytes.index(bytes, text, from)
            from = at + text.size
            following = bytes[from]?.try(&.unsafe_chr)
            return true unless (at > 0 && bytes[at - 1] == '<'.ord) || following.try { |c| c.ascii_alphanumeric? || c.in?('-', '_') }
          end
          false
        end

        # A name with one of these is a program, however long it is.
        PROGRAMS = {".php", ".asp", ".aspx", ".jsp", ".jspx", ".do", ".action", ".cgi", ".cfm"}

        # The path with its ids folded, and an article's title as the last segment of a longer one: a blog
        # draws all of them with one template.
        private def route(path : String) : String
          return "#{route(path.rstrip('/'))}/" if path.size > 1 && path.ends_with?('/')
          dir, _, name = fold_ids(path).rpartition('/')
          return "#{dir}/#{name}" if PROGRAMS.any? { |ending| name.downcase.ends_with?(ending) }
          !dir.empty? && (name.count('-') >= 2 || name.includes?('%') || name.bytesize > 24) ? "#{dir}/{title}" : "#{dir}/#{name}"
        end
      end
    end
  end
end
