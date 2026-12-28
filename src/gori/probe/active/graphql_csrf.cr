require "json"
require "uri"
require "./types"
require "./evidence"
require "./graphql_batching"
require "./graphql_introspection"
require "../passive/cacheable_api"
require "../secret_params"
require "../../graphql"
require "../../raw_json"
require "../../fuzz/content_length"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Whether another site can run GraphQL mutations with a visitor's cookies. A GraphQL client sends
      # `application/json`, which a page of another origin may not send without a CORS preflight, so an
      # API often has no other CSRF protection. A server that also takes a mutation from a GET, or from
      # one of the body types an HTML form or a `no-cors` fetch can send, has none.
      #
      # DELIBERATE SAFE_METHODS EXCEPTION, as `GraphqlIntrospection`'s: a captured mutation is never sent
      # again. The only one is `mutation{<alias>:__typename}`, whose one field is the introspection of
      # the root's own name, so no resolver runs and nothing is written.
      #
      # Each request is what a browser would send for another site, and no more: the cookies, a foreign
      # `Origin` where a browser adds one, the `Sec-Fetch-*` headers, and none of the captured custom
      # headers. So a server that checks the origin, a CSRF header or a preflight header (Apollo's
      # `csrfPrevention`) refuses it, and that is no finding.
      #
      # A server can also run the request as nobody (Rails `protect_from_forgery with: :null_session`).
      # So when the captured operation is a query, the way that worked carries it once more, and its
      # answer must still have what the captured one had. Where there is no such query, the evidence says
      # that the session was not checked. A guard on single mutations is not seen.
      #
      # Asked only where the cookies are what signs the request in: one that also carries an
      # `Authorization` or another credential header has one that no other site can attach. The answer
      # must be the one key asked for, under `data`, by a name nothing else holds. A server that reports
      # an error, answers from the query root of a schema without mutations or echoes the request has none.
      class GraphqlCsrf < Rule
        PROBE_ORIGIN = "https://gori-csrf-probe.example"

        # What a browser adds to a request of its own accord.
        BROWSER_HEADERS = Set{"host", "user-agent", "cookie", "accept-language"}

        # A header that holds a credential, unless it is a CSRF token. An author or the index of a signed-in
        # account (`X-Goog-AuthUser`) is none.
        CREDENTIAL = /auth(?!or(?!i[sz])|user)|token|secret|session|credential|jwt|api[-_]?key|access[-_]?key/i
        # A CSRF token that `SecretParams` does not know, as ASP.NET Core and Nextcloud name theirs.
        ANTI_FORGERY = /forgery|request-?(?:verification-?)?token/i

        # A captured query longer than this is not put in a URL.
        MAX_URL_QUERY = 6000

        # Refusals of a request for its size, which say nothing about who sent it.
        TOO_LONG = {413, 414, 431}

        # The ways another site can send the operation, in the order they are tried. A GET goes first:
        # following a link is enough, and it takes `SameSite=Lax` cookies along.
        enum Way
          Get
          Form
          Text
          Multipart

          def label : String
            case self
            in Get       then "GET"
            in Form      then "POST application/x-www-form-urlencoded"
            in Text      then "POST text/plain"
            in Multipart then "POST multipart/form-data"
            end
          end
        end

        def info : RuleInfo
          RuleInfo.new("graphql_csrf", "GraphQL CSRF",
            "Sends a mutation without side effects to a cookie-authenticated GraphQL endpoint as a page of " \
            "another site could (GET, form, text/plain, multipart); flags a server that runs it.",
            Category::ACTIVE)
        end

        # One per `Way`, until one works, and the captured query.
        def requests_per_flow : Range(Int32, Int32)
          1..Way.values.size + 1
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |path| endpoint_key(detail, "GET", path) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path = gate(detail) || return nil
          name = GraphqlBatching.alias_canary
          mutation = {"query" => "mutation{#{name}:__typename}"}
          requests = Way.values.map { |way| request(detail.request_head, path, way, mutation) }
          requests << requests[0] if captured_query(detail) # replaced by `followup`
          Plan.new(requests[0], [Param.new("alias", path, name)], endpoint_key(detail, "GET", path), requests[1..])
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          works = !works?(plan, results).nil?
          results.size < Way.values.size ? works : !works
        end

        # The captured query, sent the way that worked.
        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          return plan.followups[index] if results.size < Way.values.size
          way = works?(plan, results) || return nil
          query = captured_query(detail) || return nil
          return nil if way.get? && URI::Params.encode(query).bytesize > MAX_URL_QUERY
          request(detail.request_head, plan.params.first.name, way, query)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          way = works?(plan, results) || return [] of Detection
          again = results[Way.values.size]?.try { |result| result if shows_who?(result) }
          return [] of Detection if again && as_nobody?(detail, again)
          [Detection.new("graphql_csrf", Category::ACTIVE, detail.row.host, detail.row.url,
            "GraphQL mutations accepted from another site (CSRF)",
            way.get? ? Store::Severity::Medium : Store::Severity::Low,
            evidence(plan.params.first.name, "#{way.label}#{" (session not checked)" unless again}"), detail.row.id, leg: way.value)]
        rescue
          [] of Detection
        end

        # A long path is cut rather than what was found there.
        private def evidence(path : String, found : String) : String
          "#{path[0, 118 - found.size]}: #{found}"
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def works?(plan : Plan, results : Array(Repeater::Result)) : Way?
          Way.values.find { |way| results[way.value]?.try { |result| ran?(plan, result) } }
        end

        # Whether the server ran the operation: a 2xx whose `data` holds the alias and nothing else, as
        # the name of a type.
        private def ran?(plan : Plan, result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          text, name = decoded_text(result), plan.params.first.canary
          return false unless text.includes?(name)
          data = JSON.parse(text).as_h?.try(&.["data"]?).try(&.as_h?) || return false
          root = data[name]?.try(&.as_s?).presence
          data.size == 1 && !root.nil? && !root.downcase.includes?("query")
        rescue JSON::ParseException
          false
        end

        # The captured operation as the members of a request, when it is a query that got its data.
        private def captured_query(detail : Store::FlowDetail) : Hash(String, String)?
          op = Graphql.from_flow(Proxy::Codec::Http1.parse_request_line(detail.request_head)[1], detail.request_head, detail.request_body) || return nil
          return nil unless op.form.json? || op.form.query? || op.form.urlencoded?
          return nil if WRITES.matches?(op.query) || captured_data(detail).nil?
          members = {"query" => op.query}
          op.variables.try { |variables| members["variables"] = JSON.parse(variables).to_json }
          op.operation.try { |operation| members["operationName"] = operation }
          members
        rescue JSON::ParseException
          nil
        end

        WRITES = Utf8.tolerant(/\b(?:mutation|subscription)\b/)

        # What the captured operation got without an error, nil for nothing. Empty where the answer is too
        # long to be read whole.
        private def captured_data(detail : Store::FlowDetail) : Hash(String, JSON::Any)?
          head = detail.response_head || return nil
          text = decoded_text(head, detail.response_body)
          return {} of String => JSON::Any if text.bytesize >= ANSWER_CAP
          answer = members(text) || return nil
          return nil if answer["errors"]?.try(&.as_a?).try { |errors| !errors.empty? }
          answer["data"]?.try(&.as_h?).try { |data| data unless data.empty? }
        end

        private def members(text : String) : Hash(String, JSON::Any)?
          JSON.parse(text).as_h?
        rescue JSON::ParseException
          nil
        end

        # Whether an answer to the captured query can tell a session from none.
        private def shows_who?(again : Repeater::Result) : Bool
          Evidence.answered?(again) && !TOO_LONG.includes?(probe_status(again))
        end

        # Whether the captured query lost what it had: null, or nothing, in place of a value. An error
        # beside the data is no loss.
        private def as_nobody?(detail : Store::FlowDetail, again : Repeater::Result) : Bool
          text = decoded_text(again)
          return false if text.bytesize >= ANSWER_CAP
          was = captured_data(detail) || return false
          now = members(text).try(&.["data"]?).try(&.as_h?) || return true
          # Too long to compare, and now less than half of what was read of it: the data is gone.
          return text.bytesize < ANSWER_CAP // 2 if was.empty?
          was.any? { |name, value| now[name]?.nil? || !still?(value, now[name]) }
        end

        # Of two lists only that neither is empty: the first of them may be another one now, of another type.
        private def still?(was : JSON::Any, now : JSON::Any) : Bool
          if members = was.as_h?
            others = now.as_h? || return false
            members.all? { |name, value| others[name]?.try { |other| still?(value, other) } }
          elsif list = was.as_a?
            others = now.as_a? || return false
            list.empty? || !others.empty?
          else
            was.raw.nil? || !now.raw.nil?
          end
        end

        # The path of a GraphQL endpoint that a cookie alone signs in to, else nil.
        private def gate(detail : Store::FlowDetail) : String?
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed? || !req.method.upcase.in?("GET", "HEAD", "POST")
          return nil unless req.headers.get_all("Cookie").any? { |line| line.split(';').any? { |crumb| session?(crumb) } }
          return nil if req.headers.any? { |header| credential?(header.name) && !header.value.strip.empty? }
          return nil unless GraphqlIntrospection.endpoint?(detail, req.target)
          path_only(Active.origin_form(req.target))
        end

        private def credential?(name : String) : Bool
          name = name.scrub
          name.compare("cookie", case_insensitive: true) != 0 && CREDENTIAL.matches?(name) &&
            !SecretParams.anti_csrf?(name) && !ANTI_FORGERY.matches?(name)
        end

        private def session?(crumb : String) : Bool
          Passive::CacheableApi.app_cookie?(crumb.to_slice) && !SecretParams.anti_csrf?(crumb.partition('=')[0].strip.scrub)
        end

        private def request(head : Bytes, path : String, way : Way, members : Hash(String, String)) : Bytes
          encoded = URI::Params.encode(members)
          json = JSON.build do |io|
            io.object { members.each { |name, value| name == "variables" ? io.field(name) { io.raw(value) } : io.field(name, value) } }
          end
          boundary = "----gori#{Random::Secure.hex(6)}"
          type, body = case way
                       in Way::Get       then {nil, nil}
                       in Way::Form      then {"application/x-www-form-urlencoded", encoded}
                       in Way::Text      then {"text/plain;charset=UTF-8", json}
                       in Way::Multipart then {"multipart/form-data; boundary=#{boundary}", parts(boundary, {"operations" => json, "map" => "{}"})}
                       end
          bytes = rebuild(head, nil) do |lines|
            version = GraphqlIntrospection.request_version(lines[0])
            kept = lines[1..].select { |line| BROWSER_HEADERS.includes?(header_name(line)) }
            lines.clear
            lines << (way.get? ? "GET #{path}?#{encoded} #{version}" : "POST #{path} #{version}")
            lines.concat(kept)
            lines.concat(way.get? ? NAVIGATION : FETCH)
            lines << "Content-Type: #{type}" if type
          end
          return bytes unless body
          Fuzz::ContentLength.sync(bytes + body.to_slice, true)
        end

        # The headers of a link that is followed, which is what takes `SameSite=Lax` cookies along, and
        # those of a `no-cors` fetch.
        NAVIGATION = ["Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                      "Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document"]
        FETCH = [GraphqlIntrospection::ACCEPT, "Origin: #{PROBE_ORIGIN}",
                 "Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: no-cors", "Sec-Fetch-Dest: empty"]

        private def parts(boundary : String, fields : Hash(String, String)) : String
          String.build do |io|
            fields.each do |name, value|
              io << "--" << boundary << "\r\nContent-Disposition: form-data; name=\"" << name << "\"\r\n\r\n" << value << "\r\n"
            end
            io << "--" << boundary << "--\r\n"
          end
        end
      end
    end
  end
end
