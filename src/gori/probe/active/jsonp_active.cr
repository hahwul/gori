require "./types"
require "./cross_site"
require "./csrf_answer"
require "./evidence"
require "../passive/jsonp"
require "../../media_type"
require "../../miner/types"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # A JSON endpoint that wraps its answer in a call when it is asked to. Frameworks and gateways do that for
      # every route once JSONP is switched on, though no page uses it any more, and then any site can load the
      # user's data as a script (`Passive::Jsonp`, which sees only an endpoint that was called so).
      #
      # One request asks as a `<script>` on another site does: the browser's own headers and the cookies, no
      # custom header, and the usual names of the callback parameter, each with a name of its own as the value.
      # An answer that is a call of one of them, with data in it and in a type that a browser runs, is asked for
      # once more without the session. What anybody gets anyway is no exposure, nor is what differs between the
      # captured answer and this one as well: a price, a counter, a list in random order. So a user's own
      # counter is not found where nothing else in the answer is theirs.
      #
      # Findings fold into `jsonp_credentialed`. Asked only where the cookies are what signs the request in.
      class JsonpActive < Rule
        # Those that frameworks have as their default.
        NAMES = {"callback", "jsonp", "cb", "jsoncallback"}
        # A request that has one of these and got JSON was asked already.
        CALLBACKS = Set{"callback", "cb", "jsonp", "jsonpcallback", "jsoncallback", "jsonp_callback", "json_callback", "_callback"}

        def info : RuleInfo
          RuleInfo.new("jsonp_active", "JSONP data exposure (active)",
            "Adds callback parameters to a cookie-authenticated JSON request, as a script on another site would, and flags " \
            "data that comes back as a call to one of them.",
            Category::CORS)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |(path, query)| key_string(detail, path, query) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path, query = gate(detail) || return nil
          params = NAMES.map { |name| Param.new("query", name, Miner::Canary.fresh, minted: true) }.to_a
          added = params.join('&') { |param| "#{param.name}=#{param.canary}" }
          asked = rebuild(rebuild_query(detail.request_head, nil, path, query.empty? ? added : "#{query}&#{added}"), nil) do |lines|
            lines[1..] = lines[1..].select { |line| CrossSite::BROWSER_HEADERS.includes?(header_name(line)) } + SCRIPT
          end
          nobody = rebuild(asked, nil) do |lines|
            lines.map! { |line| header_name(line) == "cookie" ? CrossSite.without_session(line) : line }.reject!(&.empty?)
          end
          Plan.new(asked, params, key_string(detail, path, query), [nobody])
        end

        private def key_string(detail : Store::FlowDetail, path : String, query : String) : String
          endpoint_key(detail, "GET", "#{fold_ids(path)}#{Route.handler(detail, URI::Params.parse(query).to_a)}")
        end

        # What a browser sends for a `<script src>` of another site.
        SCRIPT = ["Accept: */*", "Referer: #{CrossSite::ORIGIN}/", "Sec-Fetch-Site: cross-site",
                  "Sec-Fetch-Mode: no-cors", "Sec-Fetch-Dest: script"]

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          called(plan, results[0]).nil?
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          param, data = called(plan, results[0]) || return [] of Detection
          nobody = results[1]? || return [] of Detection
          return [] of Detection if !Evidence.answered?(nobody) || answer_of(nobody).anyones?(answer_of(results[0]))
          theirs = Passive::Jsonp.called(decoded_text(nobody), param.canary)
          return [] of Detection if theirs && (captured = captured_data(detail)) && same_kind?(captured, data) && anybodys?(captured, data, theirs)
          [Detection.new("jsonp_credentialed", Category::CORS, detail.row.host, detail.row.url,
            "JSONP response readable by any origin", Store::Severity::Medium,
            "#{param.name} parameter added, other data without the session", detail.row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          [] of Detection
        end

        private def captured_data(detail : Store::FlowDetail) : JSON::Any?
          detail.response_head.try { |head| RawJson.parse(decoded_text(head, detail.response_body)) }
        rescue JSON::ParseException
          nil
        end

        # Not where the call holds the captured answer in an envelope.
        private def same_kind?(one : JSON::Any, two : JSON::Any) : Bool
          one.as_h?.try(&.keys.to_set) == two.as_h?.try(&.keys.to_set)
        end

        # How deep a list in another order is looked for, which reads all that it holds.
        ORDERED = 4

        # Whether `theirs` has all that the two answers to the session have in common.
        private def anybodys?(one : JSON::Any, two : JSON::Any, theirs : JSON::Any, depth : Int32 = 0) : Bool
          return true if one.raw.class != two.raw.class
          return false if theirs.raw.class != two.raw.class
          case two.raw
          when Hash  then same_members?(one.as_h, two.as_h, theirs.as_h, depth)
          when Array then same_items?(one.as_a, two.as_a, theirs.as_a, depth)
          else            one != two || theirs == two
          end
        end

        private def same_members?(one : Hash(String, JSON::Any), two : Hash(String, JSON::Any), theirs : Hash(String, JSON::Any), depth : Int32) : Bool
          return false if theirs.empty? && !two.empty?
          two.all? do |name, value|
            before = one[name]? || next true
            theirs[name]?.try { |held| anybodys?(before, value, held, depth + 1) } || false
          end
        end

        # A list that grew since the capture is somebody's where nobody else gets any of it. The same in
        # another order is no other list.
        private def same_items?(one : Array(JSON::Any), two : Array(JSON::Any), theirs : Array(JSON::Any), depth : Int32) : Bool
          return two.empty? || !theirs.empty? if one.size != two.size
          return false if theirs.size != two.size
          two.each_index.all? { |i| anybodys?(one[i], two[i], theirs[i], depth + 1) } || (depth < ORDERED && theirs.tally == two.tally)
        end

        # The parameter whose value the answer calls, and with what. A refusal is no data.
        private def called(plan : Plan, result : Repeater::Result) : {Param, JSON::Any}?
          return nil unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          headers = Proxy::Codec::Http1.parse_response_head(result.head).headers
          type = headers.get?("Content-Type")
          return nil unless Passive::Jsonp.runs_as_script?(type, headers)
          text = decoded_text(result)
          plan.params.each do |param|
            data = Passive::Jsonp.called(text, param.canary) || next
            refused = text.bytesize <= CsrfAnswer::SHORT && CsrfAnswer.new(probe_status(result), result.head, data.to_json).failed?(empty: true)
            return {param, data} unless refused
          end
          nil
        end

        private def answer_of(result : Repeater::Result) : CsrfAnswer
          CsrfAnswer.new(probe_status(result), result.head, decoded_text(result))
        end

        # {path, query} of a GET that cookies sign in and that got data as JSON.
        private def gate(detail : Store::FlowDetail) : {String, String}?
          row = detail.row
          return nil unless row.method == "GET" && (200..299).includes?(row.status || 0) && Gori::MediaType.json_document?(row.content_type)
          return nil if Proxy::Codec::Http1.obfuscated_header?(detail.request_head)
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil if req.malformed? || !CrossSite.cookie_signs_in?(req)
          path, query = split_target(Active.origin_form(req.target))
          return nil if query.split('&').any? { |pair| CALLBACKS.includes?(pair.partition('=')[0].downcase) }
          {path, query} if data?(detail)
        end

        private def data?(detail : Store::FlowDetail) : Bool
          head = detail.response_head || return false
          text = decoded_text(head, detail.response_body)
          text.lstrip.starts_with?(/[{\[]/) && !CsrfAnswer.new(detail.row.status || 0, head, text).failed?(empty: true)
        end
      end
    end
  end
end
